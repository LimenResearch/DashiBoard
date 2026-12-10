# What streams a run's progress as it happens (the registry, `registry.jl`, keeps the record). Each is
# a list, called in order with the run's id first: `f(run_id)` after the load and the selection,
# `f(run_id, node)` after each node trains, `f(run_id, node, output_names)` after each evaluates.
# Train and eval run on several threads at once.
const LOAD_CALLBACK = ScopedValue{Vector{Any}}(Any[])
const SELECT_CALLBACK = ScopedValue{Vector{Any}}(Any[])
const TRAIN_CALLBACK = ScopedValue{Vector{Any}}(Any[])
const EVAL_CALLBACK = ScopedValue{Vector{Any}}(Any[])

fire(callbacks, run_id, args...) = foreach(f -> f(run_id, args...), callbacks)

abstract type ValidatedCallable end

# simple case: `x` is a callable and already validated struct
get_thunk(x::ValidatedCallable) = x

get_thunk(::Type{T}, spec::AbstractDict) where {T} = get_thunk(T(spec))

@kwarg struct FilesConfig
    files::Vector{String}
end

@constructible FilesConfig

@kwarg struct TableConfig
    id_var::String
    table::String
    schema::Maybe{String} = nothing
end

@constructible TableConfig

# `run_id`, on the three requests, names the run a registry (`registry.jl`) records the step under.
@kwarg struct LoadFiles <: ValidatedCallable
    files::FilesConfig
    table::TableConfig
    run_id::Maybe{Int64} = nothing
end

@constructible LoadFiles

function (load::LoadFiles)()
    (; files, table, run_id) = load
    paths = data_path.(files.files)
    DataIngestion.load_files(REPOSITORY[], paths, table.table; table.schema, row_number = table.id_var)
    summaries = DataIngestion.summarize(REPOSITORY[], table.table; table.schema)
    log_load(REGISTRY[], run_id, load, summaries)
    fire(LOAD_CALLBACK[], run_id)
    return summaries
end

# A load from a source only the store can read (an external database table, say): DashiBoard passes
# `source` through without looking at it, and the table comes out as a file load's would.
@kwarg struct LoadSource <: ValidatedCallable
    source::StringDict
    table::TableConfig
    run_id::Maybe{Int64} = nothing
end

@constructible LoadSource

function (load::LoadSource)()
    (; source, table, run_id) = load
    load_data!(STORE[], REPOSITORY[], source, table.table; table.schema, row_number = table.id_var)
    summaries = DataIngestion.summarize(REPOSITORY[], table.table; table.schema)
    log_load(REGISTRY[], run_id, load, summaries)
    fire(LOAD_CALLBACK[], run_id)
    return summaries
end

@kwarg struct SelectionConfig
    filters::Vector{Filter}
    cols::Maybe{Vector{String}} = nothing
end

@constructible SelectionConfig

@kwarg struct SelectData <: ValidatedCallable
    source::TableConfig
    destination::TableConfig
    selection::SelectionConfig
    run_id::Maybe{Int64} = nothing
end

@constructible SelectData

function (select::SelectData)()
    (; source, destination, selection, run_id) = select
    (; table, schema) = destination
    virtual = true
    # work-around in case source and destination belong to different schemas
    DuckDBUtils.with_table_name(REPOSITORY[]; schema, virtual) do src
        DuckDBUtils.replace_table(
            REPOSITORY[],
            "FROM $(DuckDBUtils.in_schema(source.table, source.schema))", src;
            schema, virtual
        )
        transform = isnothing(selection.cols) ? identity : Select(args = Get.(selection.cols))
        DataIngestion.select(
            REPOSITORY[], selection.filters, src => table; schema, transform
        )
    end
    log_select(REGISTRY[], run_id, select)
    fire(SELECT_CALLBACK[], run_id)
    return
end

@kwarg struct PipelineConfig
    nodes::Vector{StringDict} = StringDict[]
    groups::StringDict = StringDict()
end

@constructible PipelineConfig

"""
    struct Result
        summaries::Vector{VariableSummary}
        visualization::String
        graph::String
        report::Vector{StringDict}
        run_id::Union{Int64, Nothing}
    end

Structure to encode outcome of training or evaluation run. `run_id` is the run's id, for a later
run to name as `from_id`; `nothing` when neither the caller nor a registry gave one.
"""
@kwarg struct Result
    report::Vector{StringDict}
    visualization::Vector{Maybe{String}}
    summaries::Vector{VariableSummary}
    graph::String
    run_id::Maybe{Int64} = nothing
end

@constructible Result

@kwarg struct RunPipeline
    table::TableConfig
    proxy::TableConfig = table
    pipeline::PipelineConfig
    train::Bool
    run_id::Maybe{Int64} = nothing
    # The run whose weights this one starts from: evaluated as trained there, or trained further.
    from_id::Maybe{Int64} = nothing
    # Where a registry exports the run's outputs; passed to it unread.
    destination::Maybe{StringDict} = nothing
end

@constructible RunPipeline

function get_thunk(rp::RunPipeline)
    table, proxy, config, train = rp.table, rp.proxy, rp.pipeline, rp.train
    may_refer = referable(config.nodes, config.groups)
    cols = DuckDBUtils.colnames(REPOSITORY[], proxy.table; proxy.schema)

    # Before building: see `empty_group_issues` for why construction cannot report this itself.
    # The cards' own schema failures go out in the same answer (`card_schema_issues`), groups
    # first as in the document.
    empty = empty_group_issues(config.groups)
    if !isempty(empty)
        issues = vcat(empty, card_schema_issues(config.nodes, config.groups, cols))
        failure = (;
            kind = "pipeline", cols,
            errors = [issue.message for issue in issues], issues, referable = may_refer,
        )
        throw(DashiBase.StructuredException(to_config(failure)))
    end

    # With a registry, evaluating without training has to say whose weights to use: there are none
    # in the request otherwise. Here rather than at construction so the probe reports it too.
    if !train && isnothing(rp.from_id) && !isnothing(REGISTRY[])
        issue = (;
            pointer = "/from_id",
            reason = "required",
            severity = "error",
            found = nothing,
            allowed = nothing,
            missing = ["from_id"],
            related = String[],
            message = "an evaluation names the run to take the weights from (`from_id`)",
        )
        failure = (; kind = "pipeline", cols, errors = [issue.message], issues = [issue], referable = may_refer)
        throw(DashiBase.StructuredException(to_config(failure)))
    end

    # Running is the one step nothing static can vet. The probe answers everything that can be
    # known from the document alone, so what reaches here is a fault of the *data* — PCA asked for
    # more components than there are columns, a model that will not converge — and it surfaces only
    # by being run.
    pipeline = try
        Pipelines.Pipeline(config.nodes, config.groups, cols)
    catch exception
        exception isa Exception || rethrow()
        # Always `pipeline`: this route resolves and never runs, so a fault it can see is by
        # construction a fault of the document. Deliberately not logged — the probe fires on every
        # edit, and most edits are documents the author has not finished writing yet.
        failure = (; build_failure(config.nodes, config.groups, exception)..., cols, referable = may_refer)
        throw(DashiBase.StructuredException(to_config(failure)))
    end
    # Sent with every answer below, so a picker offers an item only what cannot make a loop.

    absent = Dict(Pipelines.unproduced_references(pipeline, cols))
    # Sized from the loaded table; what earlier cards add is not in it yet and counts as one column.
    unfit = model_issues(REPOSITORY[], pipeline, proxy.table; proxy.schema)
    # `Pipelines.get_id` is the naming rule everything else uses; inventing an index here made
    # this the third answer to "what is this node called" in three files.
    ids = Pipelines.get_id.(config.nodes)

    # The second source of pointed failures. An unproduced reference is addressed at *node*
    # granularity, not at the selector item that named it: resolution returns the column list and
    # keeps no provenance back to the item, so `{cols = "PRES", through = [...]}` cannot be
    # singled out from its siblings. Reported in the same shape as a schema failure so a form
    # iterates one list, with `reason` telling them apart.
    unproduced_issues = [
        (;
            pointer = "/nodes/$(i - 1)/card",
            reason = "unproduced",
            # an error: nothing produces the column, so the document cannot run
            severity = "error",
            found = nothing,
            allowed = nothing,
            missing = names,
            related = String[],
            message = "nothing produces " * join(names, ", "),
        )
            for (i, names) in sort!(collect(absent), by = first)
    ]
    nodes = map(enumerate(pipeline.nodes)) do (i, node)
        return (;
            id = ids[i],
            inputs = Pipelines.get_node_inputs(node),
            outputs = Pipelines.get_node_outputs(node),
            unproduced = get(absent, i, String[]),
            # What a `through` chain may do with this node, so a picker offers only chains the
            # pipeline would accept rather than guessing from which columns the node reads.
            through = Pipelines.through_options(node),
            # What a selection may narrow this node to: each named product with its columns.
            products = Pipelines.product_outputs(node),
            # What the card's lists resolved to, where a form has to spell them out — one row
            # per column to choose a transform for, say. Empty for most cards.
            lists = Pipelines.resolved_lists(Pipelines.get_card(node)),
        )
    end

    # Errors first, then warnings: a client reading the list top-down sees what blocks the run
    # before what merely deserves a look.
    issues = vcat(unproduced_issues, unfit, overwrite_warnings(pipeline, cols))
    probe = (;
        cols,
        nodes,
        referable = may_refer,
        source_vars = Pipelines.get_source_vars(pipeline),
        output_vars = Pipelines.get_output_vars(pipeline),
        errors = String[],
        issues,
    )
    # A reference nothing produces, or a model that cannot be built, is a fault of the document
    # found by resolving rather than by running: the document is refused, with everything the
    # probe found, so a form marks the nodes as it does for any other refusal.
    if !isempty(absent) || !isempty(unfit)
        errors = [issue.message for issue in issues if issue.severity == "error"]
        failure = (; probe..., kind = "pipeline", errors)
        throw(DashiBase.StructuredException(to_config(failure)))
    end

    # Called with the id the caller issued for the whole run (`execute_pipeline`), or on its own.
    function run(run_id = rp.run_id)
        # Read here, not in the threads Pipelines starts: each node calls them as it finishes.
        train_callbacks, eval_callbacks = TRAIN_CALLBACK[], EVAL_CALLBACK[]
        train_callback = node -> fire(train_callbacks, run_id, node)
        eval_callback = (node, output_names) -> fire(eval_callbacks, run_id, node, output_names)
        return try
            isnothing(rp.from_id) || load_weights!(STORE[], rp.from_id, pipeline.nodes)
            if train
                Pipelines.train_evaljoin!(
                    REPOSITORY[], pipeline, table.table, table.id_var;
                    train_callback, eval_callback, table.schema
                )
                # After evaluation, not per node as each trains: evaluating replaces a node's state.
                # A run with no id could never be named again, so there is nothing to keep it under.
                isnothing(run_id) || save_weights(STORE[], run_id, pipeline.nodes)
            else
                Pipelines.evaljoin(
                    REPOSITORY[], pipeline, table.table, table.id_var;
                    eval_callback, table.schema
                )
            end
            # FIXME: this signature should include table, schema and id_var
            report = Pipelines.report(REPOSITORY[], pipeline.nodes)
            vs = Pipelines.visualize(REPOSITORY[], pipeline.nodes)
            visualization = stringify_visualization.(vs)
            graph = sprint(Pipelines.graphviz, pipeline)
            # Recomputed: the pipeline has added its output columns since `available` was taken.
            summaries = DataIngestion.summarize(REPOSITORY[], table.table; table.schema)
            Result(; report, visualization, summaries, graph, run_id)
        catch exception
            exception isa Exception || rethrow()
            # Logged, unlike the probe's: this one was asked for deliberately, and an operator wants
            # the backtrace whether the cause was the data or a bug of ours.
            handler = train ? "train-evaluate-pipeline" : "evaluate-pipeline"
            @error "$(handler): the run failed" exception = (exception, catch_backtrace())
            failure = failure_report(:execution, exception)
            throw(DashiBase.StructuredException(to_config(failure)))
        end
    end
    return ProbedThunk(run, probe)
end

@kwarg struct ExportData <: ValidatedCallable
    table::TableConfig
    destination::String
    format::String
    cols::Maybe{Vector{String}} = nothing
end

function ((; table, destination, format, cols)::ExportData)()
    q = isnothing(cols) ? From(table.table) : From(table.table) |> Select(args = Get.(cols))
    return export_table(REPOSITORY[], q, destination; format, table.schema, use_tmp_file = false)
end
