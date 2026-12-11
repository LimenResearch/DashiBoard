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

# `key_columns` as a request gives them, one column or a list in numbering order, as a list: from
# a dict through the field's `lift`, from keywords through the positional methods below.
key_column_list(key_columns::AbstractString) = [key_columns]
key_column_list(key_columns) = Vector{String}(key_columns)

"""
    LoadFiles(; files::FilesConfig, table::TableConfig, key_columns = String[])

A load of files from the data directory. `key_columns` are the columns that together identify one
row, in the order rows are numbered; without them, rows are numbered in the order they are read.
A request gives them as one column or a list; one column is kept as a list of one.
"""
@kwarg struct LoadFiles <: ValidatedCallable
    files::FilesConfig
    table::TableConfig
    key_columns::Vector{String} = String[] &(lift = key_column_list,)
end

@constructible LoadFiles

LoadFiles(files, table, key_columns::AbstractString) = LoadFiles(files, table, key_column_list(key_columns))

"""
    LoadSource(; source::StringDict, table::TableConfig, key_columns = String[])

A load from a source only the store can read, an external database table say. DashiBoard passes
`source` to the store without reading it, and the table comes out as a file load's would, with
`key_columns` as for [`LoadFiles`](@ref).
"""
@kwarg struct LoadSource <: ValidatedCallable
    source::StringDict
    table::TableConfig
    key_columns::Vector{String} = String[] &(lift = key_column_list,)
end

@constructible LoadSource

LoadSource(source, table, key_columns::AbstractString) = LoadSource(source, table, key_column_list(key_columns))

# Both loads are `DataIngestion.load_relation`: files through their reader, a source through the
# relation the store names.
fill_table!((; files, table, key_columns)::LoadFiles) = DataIngestion.load_files(
    REPOSITORY[], data_path.(files.files), table.table;
    table.schema, row_number = table.id_var, order_by = key_columns
)

fill_table!((; source, table, key_columns)::LoadSource) = DataIngestion.load_relation(
    REPOSITORY[], source_reader(STORE[], source), table.table;
    table.schema, row_number = table.id_var, order_by = key_columns
)

# Where a request names what was loaded.
origin_pointer(::LoadFiles) = "/files"
origin_pointer(::LoadSource) = "/source"

# A load the relation's columns refuse, before anything is written, as the issue the route answers
# with: a column named as the row id, which DuckDB would keep while renaming the row id so every
# join would silently use the source's values; or key columns the relation does not have.
function column_issue(load::Union{LoadFiles, LoadSource}, (; reason, columns)::DataIngestion.ColumnError)
    if reason == "reserved"
        id_var = only(columns)
        message = "column `$(id_var)` is reserved by DashiBoard; rename it before loading"
        return issue(; pointer = origin_pointer(load), reason, severity = "error", found = id_var, message)
    else
        message = "key columns not in the data: $(join(columns, ", "))"
        return issue(; pointer = "/key_columns", reason, severity = "error", found = columns, message)
    end
end

"""
    Loaded(; summaries, issues)

What a load answers: a summary per column, and warnings on its `key_columns` (see
[`key_issues`](@ref)).
"""
@kwarg struct Loaded
    summaries::Vector{VariableSummary}
    issues::Vector{Any}
end

@constructible Loaded

function (load::Union{LoadFiles, LoadSource})()
    (; table) = load
    # The load runs after its route's `StructuredHandler` has returned, so a refusal answers with
    # the load routes' kind itself.
    try
        fill_table!(load)
    catch err
        err isa DataIngestion.ColumnError || rethrow()
        throw_failure(:load, RefusedError([column_issue(load, err)]))
    end
    record = write_load_record(REPOSITORY[], load)
    summaries = DataIngestion.summarize(REPOSITORY[], table.table; table.schema)
    return Loaded(; summaries, issues = key_issues(record))
end

"""
    SelectionConfig(; filters, cols = nothing, configs = StringDict[])

The rows a run selects: `filters` applied in order, keeping the columns `cols` (all of them when
`nothing`). `configs` are the dicts the request gave `filters` as, each with its `"type"`, so a
registry records a filter in the shape a request sends it.
"""
@kwarg struct SelectionConfig
    filters::Vector{Filter}
    cols::Maybe{Vector{String}} = nothing
    configs::Vector{StringDict} = StringDict[]
end

@constructible SelectionConfig

@kwarg struct SelectData <: ValidatedCallable
    source::TableConfig
    destination::TableConfig
    selection::SelectionConfig
end

@constructible SelectData

function ((; source, destination, selection)::SelectData)()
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
    return
end

@kwarg struct PipelineConfig
    nodes::Vector{StringDict} = StringDict[]
    groups::StringDict = StringDict()
end

@constructible PipelineConfig

"""
    struct RunRecord
        pipeline::PipelineConfig
        filters::Vector{StringDict}
        key_columns::Vector{String}
        trained::Bool
        from::Maybe{Int64}
    end

What a registry recorded of a run, as [`run_record`](@ref) answers it: the `pipeline` it ran, the
`filters` that selected its rows, the `key_columns` of the load it read, whether its weights were
kept (`trained`), and the run it took weights `from`. A later run naming it as `from_id` is
checked and built from this alone. Defined here rather than in `registry.jl`, as it holds a
`PipelineConfig` and a `RunPipeline` holds it.
"""
@kwarg struct RunRecord
    pipeline::PipelineConfig
    filters::Vector{StringDict} = StringDict[]
    key_columns::Vector{String} = String[]
    trained::Bool
    from::Maybe{Int64} = nothing
end

@constructible RunRecord

"""
    struct Result
        summaries::Vector{VariableSummary}
        visualization::String
        graph::String
        report::Vector{StringDict}
        run_id::Maybe{Int64}
        key_columns::Vector{String}
    end

Structure to encode outcome of training or evaluation run. `run_id` is the id the registry issued, for a
later run to name as `from_id`; `nothing` without a registry. `key_columns` are those of the load the
run read: what a client keeps with the model, to load new rows by the same key when predicting.
"""
@kwarg struct Result
    report::Vector{StringDict}
    visualization::Vector{Maybe{String}}
    summaries::Vector{VariableSummary}
    graph::String
    run_id::Maybe{Int64} = nothing
    key_columns::Vector{String} = String[]
end

@constructible Result

"""
    RunPipeline(; table, proxy = table, pipeline, train, from_id = nothing, destination = nothing, from = nothing)

A run of `pipeline` over `table`. `from_id` names the run whose weights this one starts from,
evaluated as trained there or trained further; `from` is what the registry recorded of that run,
fetched once per request, `nothing` when it does not know it. `destination` is where the run's
outputs are written, by the store (see [`output_destination`](@ref)).
"""
@kwarg struct RunPipeline
    table::TableConfig
    proxy::TableConfig = table
    pipeline::PipelineConfig
    train::Bool
    from_id::Maybe{Int64} = nothing
    destination::Maybe{StringDict} = nothing
    from::Maybe{RunRecord} = nothing
end

@constructible RunPipeline

# Whether two pipelines hold the same cards in the same order: compared parsed, so key order,
# defaults spelled out and selectors resolving to the same columns do not count as differences.
# Node ids are not compared, as weights are set by position.
# A trained pipeline the columns cannot resolve is not the one that resolved.
function same_cards(p::Pipelines.Pipeline, trained::PipelineConfig, cols)
    q = try
        Pipelines.Pipeline(trained.nodes, trained.groups, cols)
    catch exception
        exception isa Exception || rethrow()
        return false
    end
    parsed(n) = (typeof(Pipelines.get_card(n)), to_config(Pipelines.get_card(n)), n.train, n.update, n.invert)
    return length(p.nodes) == length(q.nodes) && all(parsed(m) == parsed(n) for (m, n) in zip(p.nodes, q.nodes))
end

function get_thunk(rp::RunPipeline)
    table, proxy, config, train = rp.table, rp.proxy, rp.pipeline, rp.train
    may_refer = referable(config.nodes, config.groups)
    cols = DuckDBUtils.colnames(REPOSITORY[], proxy.table; proxy.schema)
    # The record of the loaded table, which the run's own table was selected from.
    key = read_load_record(REPOSITORY[], proxy)
    key_columns = isnothing(key) ? String[] : key.key_columns

    # A refusal of the document before it runs: a `pipeline` failure with the columns and the
    # referable items, so a form marks the cards as it does for a schema failure. Thrown as built,
    # since the pipeline routes answer through `ProbedThunk` rather than a `StructuredHandler`.
    refuse(issues) = throw(DashiBase.StructuredException(to_config((;
        kind = "pipeline", cols, errors = [issue.message for issue in issues], issues, referable = may_refer,
    ))))

    # Before building: see `empty_group_issues` for why construction cannot report this itself.
    # The cards' own schema failures go out in the same answer (`card_schema_issues`), groups
    # first as in the document.
    empty = empty_group_issues(config.groups)
    isempty(empty) || refuse(vcat(empty, card_schema_issues(config.nodes, config.groups, cols)))

    # Here rather than at construction so the probe reports it too.
    from_id_refused = from_id_issues(REGISTRY[], train, rp.from_id, rp.from)
    isempty(from_id_refused) || refuse(from_id_refused)
    # The same for where the outputs go: the run asks again just before it writes.
    try
        output_destination(rp.destination, key)
    catch exception
        exception isa RefusedError ? refuse(exception.issues) : rethrow()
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
    # Weights are set by position: an evaluation of a trained run evaluates that run's cards, the
    # recorded ones or, if the request sent its own, the same ones.
    if !isnothing(rp.from) && !same_cards(pipeline, rp.from.pipeline, cols)
        message = "the pipeline differs from the one run $(rp.from_id) trained; send `from_id` alone to use it"
        refuse([issue(; pointer = "/nodes", reason = "trained", severity = "error", message)])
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
    issues = vcat(
        unproduced_issues, unfit, overwrite_warnings(pipeline, cols),
        key_issues(key), from_id_key_issues(rp.from_id, rp.from, key),
    )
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

    # `run_id` is the id the run is kept under: `nothing` keeps no weights.
    return ProbedThunk(probe) do run_id
        return try
            isnothing(rp.from_id) || load_weights!(STORE[], rp.from_id, pipeline.nodes)
            if train
                Pipelines.train_evaljoin!(REPOSITORY[], pipeline, table.table, table.id_var; table.schema)
                # After evaluation, not per node as each trains: evaluating replaces a node's state.
                isnothing(run_id) || save_weights(STORE[], run_id, pipeline.nodes)
            else
                Pipelines.evaljoin(REPOSITORY[], pipeline, table.table, table.id_var; table.schema)
            end
            # FIXME: this signature should include table, schema and id_var
            report = Pipelines.report(REPOSITORY[], pipeline.nodes)
            vs = Pipelines.visualize(REPOSITORY[], pipeline.nodes)
            visualization = stringify_visualization.(vs)
            graph = sprint(Pipelines.graphviz, pipeline)
            # Recomputed: the pipeline has added its output columns since `available` was taken.
            summaries = DataIngestion.summarize(REPOSITORY[], table.table; table.schema)
            Result(; report, visualization, summaries, graph, run_id, key_columns)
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
end

"""
    ExportData(; table, destination, options, cols = nothing)

Write the columns `cols` of `table` to the file `destination`, with the `COPY` options `options`
(see `DataIngestion.writer_options`). Without `cols`, every column but the row id, which means
nothing outside this table and would be refused when the file is loaded again.
"""
@kwarg struct ExportData <: ValidatedCallable
    table::TableConfig
    destination::String
    options::NamedTuple
    cols::Maybe{Vector{String}} = nothing
end

function ((; table, destination, options, cols)::ExportData)()
    names = something(cols, filter(!=(table.id_var), colnames(REPOSITORY[], table.table; table.schema)))
    q = From(table.table) |> Select(args = Get.(names))
    return export_table(REPOSITORY[], q, destination; options..., table.schema, use_tmp_file = false)
end
