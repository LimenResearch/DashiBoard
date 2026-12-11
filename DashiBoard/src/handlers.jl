"""
    workspace_directory() -> String

The directory every file route is confined to, absolute and normalised.
"""
workspace_directory() = abspath(WORKSPACE[])

pointer(kind::AbstractString) = pointer(Symbol(kind))

"""
    pointer(kind::Symbol) -> String

Where the files of one kind are: `:data`, `:pipeline`, `:filter`, `:model` or `:training`. The
tables' and the configurations' directories are DataIngestion's and Pipelines' scoped values,
so a card is resolved against the same folders the Load tab lists.
"""
function pointer(kind::Symbol)
    # Pipelines' two have no default and read as unassigned until a server sets them.
    # FIXME: can these really be unassigned?
    unset(v) = isassigned(v) ? v[] : "."
    dir = kind === :data ? DataIngestion.DATA_DIR[] :
        kind === :pipeline ? PIPELINE_DIR[] :
        kind === :filter ? FILTER_DIR[] :
        kind === :model ? unset(Pipelines.MODEL_DIR) :
        kind === :training ? unset(Pipelines.TRAINING_DIR) :
        throw(ArgumentError("no such kind of file: `$(kind)`"))
    return abspath(dir)
end

data_directory() = pointer(:data)

"""
    resolve_in(base, path; what = "the workspace") -> String

`path`, read relative to `base`, as an absolute path — or an `ArgumentError` naming `what` if it
leaves that directory.

The one path function of the file routes. A client names files by the relative paths
`list-files` gave it, but nothing stops a request from saying `../../etc/passwd`, so every route
that takes a path goes through here. Compared through `relpath` rather than `startswith`, which
would let `/data-evil` pass for `/data`.
"""
function resolve_in(base::AbstractString, path::AbstractString; what::AbstractString = "the workspace")
    outside() = throw(ArgumentError("`$(path)` is outside $(what)"))
    isabspath(path) && outside()
    full = normpath(joinpath(base, path))
    rel = relpath(full, base)
    # Across drives there is no relative path, and `relpath` answers an absolute one.
    (isabspath(rel) || rel == ".." || startswith(rel, ".." * Base.Filesystem.path_separator)) && outside()
    return full
end
resolve_in_data_dir(path::AbstractString) = resolve_in(data_directory(), path; what = "the data directory")

const configuration_kind = StreamlinerCore.configuration_kind

"""
    writable(path) -> path

`path` if a client may write there, an `ArgumentError` otherwise. Two things are install's
alone: the workspace file, which names the packages a deployment installs and loads, and hidden
folders, where its environment lives. A route that could write either would let whoever reaches
the server choose the code it runs next.
"""
function writable(path::AbstractString)
    segments = splitpath(path)
    # `.` and `..` are steps, not names: whether they lead outside is the resolver's to say.
    hidden(segment) = startswith(segment, ".") && segment != "." && segment != ".."
    any(hidden, segments) && throw(ArgumentError("`$(path)` is hidden, and hidden files and folders are not written to"))
    lowercase(last(segments)) == WORKSPACE_FILE && throw(ArgumentError("`$(path)`: the workspace file is not written through the server"))
    return path
end

"""
    writable_destination(spec, base; what, check = identity, field = "path", pointer = "/" * field) -> String

The file `spec[field]` names, as an absolute path under `base` that a client may write: the one
preamble of every route that writes a file, and of a run's file destination. Refused, as a
`RefusedError` with one issue at `pointer`, when the path is

- `reserved`: hidden, or the workspace file (see [`writable`](@ref));
- `outside`: absolute, or leaving `base`, which `what` names (see [`resolve_in`](@ref));
- `exists`: an existing file, unless `spec["overwrite"]` is `true`.

`check(full)` runs between the last two, for what the route itself requires of the file (its
extension, say), and throws its own refusal. Nothing is written or made here, so the probe can
call it: the folder is made by whoever writes.
"""
function writable_destination(
        spec::AbstractDict, base::AbstractString;
        what::AbstractString, check = identity, field::AbstractString = "path",
        pointer::AbstractString = "/" * field
    )
    path = spec[field]
    refused(reason, message) = throw(RefusedError([issue(; pointer, reason, severity = "error", found = path, message)]))
    as_issue(f, reason) = try
        f()
    catch exception
        exception isa ArgumentError ? refused(reason, exception.msg) : rethrow()
    end
    as_issue(() -> writable(path), "reserved")
    full = as_issue(() -> resolve_in(base, path; what), "outside")
    check(full)
    (isfile(full) && get(spec, "overwrite", false) !== true) && refused("exists", "`$(path)` already exists")
    return full
end

"""
    table_format(pointer) -> check

A `check` for [`writable_destination`](@ref): the file is one of the formats a load reads back
(`DataIngestion.is_writable`), so a written table can be loaded to chain a pipeline on it.
Refused with reason `format`.
"""
table_format(pointer::AbstractString) = function (full)
    DataIngestion.is_writable(full) && return
    message = "`$(basename(full))`: a table is written as one of the formats a load reads"
    throw(RefusedError([issue(; pointer, reason = "format", severity = "error", found = basename(full), message)]))
end

# What makes a parsed file a document of the UI rather than a table: the keys `Download cards`
# and `Download filters` write. Told by content, not by name, so the kind survives a rename and
# a `.json` that is a real table (DataIngestion's `json_reader`) stays a table.
const DOCUMENT_SHAPES = (
    "cards" => ("nodes", "groups"),
    "filters" => ("numerical", "categorical"),
)

"""
    document_kind(parsed) -> Union{String, Nothing}

`"cards"`, `"filters"`, or `nothing` when `parsed` is neither.
"""
function document_kind(parsed)
    parsed isa AbstractDict || return nothing
    for (kind, required) in DOCUMENT_SHAPES
        all(key -> haskey(parsed, key), required) && return kind
    end
    return nothing
end

"""
    parse_document(full) -> parsed

Read a JSON or a TOML file, by extension. TOML because it is Pipelines' configuration format
and a cards document written by hand is as likely to be one; JSON because it is what the UI
writes.
"""
function parse_document(full::AbstractString)
    ext = lowercase(last(splitext(full)))
    ext == ".json" && return JSON.parsefile(full)
    ext == ".toml" && return TOML.parsefile(full)
    throw(ArgumentError("`$(basename(full))` is neither JSON nor TOML"))
end

# What a file under a kind's directory is expected to be.
const EXPECTED_KIND = Dict(:data => "table", :pipeline => "cards", :filter => "filters")

# How a kind's directory reads from the workspace: `data`, a longer path when it is nested, the
# whole path when it is elsewhere, and "." when it is the workspace itself.
function folder_label(base::AbstractString, root::AbstractString)
    # FIXME: why do we need to return this to frontend?
    rel = relpath(base, root)
    return if isabspath(rel) || rel == ".." || startswith(rel, ".." * Base.Filesystem.path_separator)
        base
    else
        rel
    end
end

"""
    list_files(_)

Every file the UI may pick, as `{files: [{path, kind}], folders: {table, cards, filters}}`
— `folders` being where each kind is listed from and saved to, as the workspace sees it,
for a form to say so.

Where a file sits says what it is offered as: a table under the data directory, a cards document
under the pipeline directory, a filters document under the filter directory, subfolders included,
each path relative to its own directory. Content still has to agree — a JSON is parsed to find
out, so a renamed document keeps its kind — and a file whose content says otherwise is reported
under `misplaced` rather than offered, so the Load tab can say why it is not there. Two kinds
sharing one directory (a flat workspace) list each file once, under the kind its content says.

What does not parse, is hidden, or is neither table nor document is not listed. A directory that
does not exist answers nothing for its kind and warns, rather than fail the whole listing.
"""
function list_files(::AbstractDict)
    files = @NamedTuple{path::String, kind::String}[]
    bases = Dict(
        :data => pointer(:data),
        :pipeline => pointer(:pipeline),
        :filter => pointer(:filter)
    )
    kinds = sort!(collect(keys(bases)), by = Fix1(getindex, EXPECTED_KIND))
    for kind in kinds
        expected_kind = EXPECTED_KIND[kind]
        files_under = DataIngestion.acceptable_paths(
            bases[kind];
            acceptable_dir = !startswith("."),
            acceptable_file = !startswith("."),
            sort = true
        )
        for path in files_under
            push!(files, (; path, kind = expected_kind))
        end
    end

    workspace = workspace_directory()
    folders = (;
        table = folder_label(bases[:data], workspace),
        cards = folder_label(bases[:pipeline], workspace),
        filters = folder_label(bases[:filter], workspace),
    )

    return function ()
        return (; files, folders)
    end
end

"""
    read_document(spec)

A cards or filters document from the workspace: `{document}`, or the failure every other route
answers with, carrying the server's sentence. A client tells the two apart by `result` vs `error`,
never by guessing at a document's keys.

The counterpart of the browser's file dialog, which read a local file the server never saw and
showed the whole disk. `kind` is what the client expects: a filters file picked where cards
were asked for is refused here, with a sentence, rather than loaded into the wrong store.
"""
read_document(spec::AbstractDict) = read_document(spec, workspace_directory())

function read_document(spec::AbstractDict, base::AbstractString; what = "the workspace")
    path, kind = spec["path"], spec["kind"]
    full = resolve_in(base, path; what)
    isfile(full) || throw(ArgumentError("`$(path)` does not exist"))
    document = parse_document(full)
    document_kind(document) == kind || throw(ArgumentError("`$(path)` is not a $(kind) document"))
    return function ()
        return (; document)
    end
end

"""
    write_document(spec)

Save a cards or filters document into the workspace, as indented JSON: `{path}`
or the failure. What keeps a document where it can be loaded again: a download leaves
the workspace, a save stays where `list-files` looks.

Refuses: a path outside the directory; a name that does not end in `.json` (TOML is read, not
written); a document whose shape is not `kind`'s; an existing file, unless `overwrite` is `true`.
A folder named on the way is made: a client that says where a file goes means it.
"""
write_document(spec::AbstractDict) = write_document(spec, workspace_directory())

function write_document(spec::AbstractDict, base::AbstractString; what = "the workspace")
    path, kind, document = spec["path"], spec["kind"], spec["document"]
    function check(full)
        lowercase(last(splitext(full))) == ".json" ||
            throw(ArgumentError("documents are saved as JSON: `$(path)` does not end in .json"))
        document_kind(document) == kind || throw(ArgumentError("this is not a $(kind) document"))
    end
    full = writable_destination(spec, base; what, check)
    return function ()
        mkpath(dirname(full))
        write(full, JSON.json(document; pretty = true))
        return (; path)
    end
end

# The routes the form saves and reads with: one per kind, a path relative to that kind's own
# directory. They are the general routes with the directory fixed, which is what enforces the
# layout — the form never calls the general ones. The kind itself is implied, so a request
# carries no `kind`, and a path that spells the folder is turned away rather than nested.

const KIND_ROUTES = (
    ("pipeline", :pipeline, "cards", :document),
    ("filters", :filter, "filters", :document),
    ("model", :model, "model", :configuration),
    ("training", :training, "training", :configuration),
)

"""
    kind_path(kind::Symbol, path) -> String

`path` under the directory of `kind`, refusing one that leaves it.
The kind's folder is implied, so `pipeline/mine.json` would nest;
and another kind's name inside it would read as that kind's folder to anyone looking.
"""
function kind_path(kind::Symbol, path::AbstractString)
    return resolve_in(pointer(kind), path; what = "the $(kind) directory")
end

"""
    list_configurations(spec)

The model and training configurations a card may name, each with what it holds:
`{model: [{name, path, text, properties}], training: [...]}`. `name` is what a card's `type`
says — a path from the directory without the extension — and `text` is the file as written, for
a form to show beside the name rather than make the author open it.
"""
function list_configurations(::AbstractDict)
    describe(kind) = map(StreamlinerCore.available_streamliner_configs(pointer(kind), string(kind))) do name
        path = string(name, ".toml")
        full = joinpath(pointer(kind), path)
        parsed = TOML.parsefile(full)
        return (; name, path, text = read(full, String), properties = get(parsed, "properties", Any[]))
    end
    return function ()
        return (; model = describe(:model), training = describe(:training))
    end
end

"""
    read_configuration(spec)

A model or a training configuration: `{text, parsed}` — the TOML as written, for
a form to show, and parsed, for it to read — or the failure. `kind` is `model` or
`training` and must be what the file is.
"""
read_configuration(spec::AbstractDict) = read_configuration(spec, workspace_directory())

function read_configuration(spec::AbstractDict, base::AbstractString; what = "the workspace")
    path, kind = spec["path"], spec["kind"]
    full = resolve_in(base, path; what)
    isfile(full) || throw(ArgumentError("`$(path)` does not exist"))
    text = read(full, String)
    parsed = TOML.parse(text)
    configuration_kind(parsed) == kind || throw(ArgumentError("`$(path)` is not a $(kind) configuration"))
    return function ()
        return (; text, parsed)
    end
end

"""
    write_configuration(spec)

Save a model or a training configuration as the TOML text given: `{path}` or the
failure. The text is parsed to check it is TOML and is the `kind` it is said to be;
it is written as sent, comments and all, since the file is what an author reads back.

Refuses as `write_document` does: a path outside the directory, a name not ending in `.toml`,
an existing file unless `overwrite` is `true`.
"""
write_configuration(spec::AbstractDict) = write_configuration(spec, workspace_directory())

function write_configuration(spec::AbstractDict, base::AbstractString; what = "the workspace")
    path, kind, text = spec["path"], spec["kind"], spec["text"]
    function check(full)
        lowercase(last(splitext(full))) == ".toml" ||
            throw(ArgumentError("configurations are saved as TOML: `$(path)` does not end in .toml"))
        parsed = try
            TOML.parse(text)
        catch err
            throw(ArgumentError("this is not TOML: $(sprint(showerror, err))"))
        end
        configuration_kind(parsed) == kind || throw(ArgumentError("this is not a $(kind) configuration"))
    end
    full = writable_destination(spec, base; what, check)
    # Written when run, not when checked, so the probe writes nothing.
    return function ()
        mkpath(dirname(full))
        write(full, text)
        return (; path)
    end
end

function load_files(spec::AbstractDict)
    # Checked here, not in `DataIngestion.data_path`, which joins `..` without looking and is
    # not ours to change: a client names files by the relative paths `list-files` gave it, and a
    # path that leaves the data directory is refused before anything is read.
    files = FilesConfig(spec)
    table = TableConfig(table = "source", id_var = ID_VAR[])
    foreach(resolve_in_data_dir, files.files)
    refuse_reserved(DataIngestion.file_columns(REPOSITORY[], data_path.(files.files)), "/files")
    return LoadFiles(; files, table, key_columns = key_columns_of(spec)) |> get_thunk
end

function load_source(spec::AbstractDict)
    # Refused before anything runs, so the probe says it too: without a store, only files load.
    isnothing(STORE[]) && throw(ArgumentError("a source was named, but no store is set"))
    source = spec["source"]
    table = TableConfig(table = "source", id_var = ID_VAR[])
    refuse_reserved(source_columns(STORE[], REPOSITORY[], source), "/source")
    return LoadSource(; source, table, key_columns = key_columns_of(spec)) |> get_thunk
end

"""
    export_selection(spec)

The `export-table` route: write the working table of the last run (the filtered source with every
column, and the run's outputs) to `spec["path"]` in the data directory, in the format its extension
names, and answer `{path, columns: [{name, type}]}`. Only formats a load reads are written (csv, tsv,
parquet, json), so the file can be loaded again to chain a pipeline on these outputs. The row id is
left out: it means nothing outside this table, and a file carrying it would be refused at load.

Refuses as [`writable_destination`](@ref) does, at `/path`: an existing file unless `overwrite` is
`true`, as `write-document` does.
"""
function export_selection(spec::AbstractDict)
    path = spec["path"]
    full = writable_destination(spec, data_directory(); what = "the data directory", check = table_format("/path"))
    table = TableConfig(table = "selection", id_var = ID_VAR[])
    export_data = ExportData(; table, destination = full, options = DataIngestion.writer_options(full))
    return function ()
        mkpath(dirname(full))
        export_data()
        columns = filter(c -> c.name != table.id_var, DuckDBUtils.coltypes(REPOSITORY[], table.table; table.schema))
        return (; path, columns)
    end
end

"""
    get_card_ir(spec)

The card descriptions a form is built from, in two halves: `cards`, the IR of every registered
card type, and `defs`, the shared vocabularies (`cols`, `nodes`, `groups`) the cards refer to.

The request carries the three vocabularies, since which nodes and groups can be referred to
depends on the document being edited. `include` names the halves wanted (default: both); `cards`
never changes while the server runs, so a client asks for `defs` alone after the first time.
"""
function get_card_ir(spec::AbstractDict)
    # An absent vocabulary is `nothing`, which means "unconstrained"; an empty list would mean
    # "nothing is allowed".
    nodes::Maybe{Vector{String}} = get(spec, "nodes", nothing)
    groups::Maybe{Vector{String}} = get(spec, "groups", nothing)
    cols::Maybe{Vector{String}} = get(spec, "cols", nothing)
    # `include` is a list, or one string standing for a list of one. The string has to be wrapped
    # by hand: `Set{String}("defs")` would iterate its characters and throw.
    wanted = get(spec, "include", ["defs", "cards"])
    wanted isa AbstractString && (wanted = [wanted])
    wanted isa AbstractVector || throw_failure(:request, ArgumentError("`include` must be a string or a list of strings"))
    return function ()
        include = Set{String}(wanted)
        parts = StringDict()
        if "defs" in include
            variable_config = Pipelines.VariableConfig(; nodes, groups, cols)
            parts["defs"] = Pipelines.ir_definitions(variable_config)
        end
        if "cards" in include
            parts["cards"] = StringDict(k => Pipelines.card_ir(k) for k in keys(Pipelines.CARD_SPECS))
        end
        return parts
    end
end

"""
    root_causes(exception) -> Vector{Exception}

Peel the scheduler off an exception, leaving what actually went wrong.

`Pipelines` evaluates nodes as tasks, so a failure inside a card reaches a handler wrapped in
`TaskFailedException` — twice over in practice, since the node loop spawns inside a spawn. Running
`showerror` on the wrapper prints the scheduler's stacktrace and not one word about the cause: a
missing column came back as "TaskFailedException" and forty lines of `threads_overloads.jl`, with
the sentence that names the fault buried two levels inside it.

A `CompositeException` expands rather than collapses, because several cards failing at once is
several things to say. `errors` is already a list, so they have somewhere to go.
"""
function root_causes(exception)::Vector{Exception}
    if exception isa TaskFailedException && exception.task.result isa Exception
        return root_causes(exception.task.result)
    elseif exception isa CompositeException
        return isempty(exception.exceptions) ? Exception[exception] :
            reduce(vcat, root_causes.(exception.exceptions))
    elseif exception isa Exception
        return Exception[exception]
    else
        # A task can fail with a value that is not an `Exception`; say so rather than throw here.
        return Exception[ErrorException(sprint(show, exception))]
    end
end

"""
    card_schema_issues(nodes, groups, cols) -> Vector

The cards' schema failures, asked for on their own — for the one case where the build cannot be
relied on to report them: a document that also has an empty group.

`empty_group_issues` has to answer before the pipeline is built (see there), and its answer must
not end the reply, or a document with an empty group *and* a broken card would name the group
only. The constructor validates the whole document before it builds anything, so a schema failure
arrives as `SchemaValidationErrors` whatever the groups hold; anything else it throws here is the
empty group's own consequence — a card built with no inputs — which `empty_group_issues` already
says in better words, and is dropped.
"""
function card_schema_issues(nodes::AbstractVector, groups::AbstractDict, cols)
    try
        Pipelines.Pipeline(nodes, groups, cols)
    catch exception
        exception isa Pipelines.SchemaValidationErrors && return Pipelines.issue_report(exception)
    end
    return []
end

"""
    loop_issues(nodes, groups) -> Vector

One issue per loop in the document's dependency graph, naming its members.

A loop is a fault of the document, not of any one card, and the sentence Graphs.jl has for it —
"The input graph contains at least one loop." — names nothing, so a client could only repeat it on
whichever card happened to be asked. The members are recoverable without sorting:
`Pipelines.dependency_graph` builds the graph and only the later topological sort throws, so the
strongly connected components with more than one vertex (or a self-edge) are exactly the loops.
Vertices are the nodes in document order, then the groups
in `pairs(groups)` order — the numbering `dependency_graph` itself uses.

The issue points at no item (`pointer = ""`): that is what tells a client it belongs to the
document. The members are under `related`, as pointers, and in the message, by name.
"""
function loop_issues(nodes::AbstractVector, groups::AbstractDict)
    graph, = Pipelines.dependency_graph(nodes, groups)
    n_nodes = length(nodes)
    group_names = collect(String, keys(groups))
    pointer(i) = i <= n_nodes ? "/nodes/$(i - 1)" :
        "/groups/" * Pipelines.escape_pointer(group_names[i - n_nodes])
    function label(i)
        i <= n_nodes || return group_names[i - n_nodes]
        id = Pipelines.get_id(nodes[i])
        return isempty(id) ? "card $(i)" : id
    end
    loops = [
        sort(component) for component in strongly_connected_components(graph)
            if length(component) > 1 || has_edge(graph, only(component), only(component))
    ]
    sort!(loops, by = first)
    return [
        (;
            pointer = "",
            reason = "loop",
            severity = "error",
            found = nothing,
            allowed = nothing,
            missing = String[],
            related = pointer.(members),
            message = "The input graph contains at least one loop: " * join(label.(members), ", "),
        )
            for members in loops
    ]
end

"""
    referable(nodes, groups)

For every card (by index) and group (by name), the nodes and groups it may refer to without
making a loop: all of them except itself and what depends on it. `nothing` when the dependency
graph cannot be built. Edges run from a dependency to what depends on it, so what depends on an
item is what can be reached from it.
"""
function referable(nodes::AbstractVector, groups::AbstractDict)
    graph, = try
        Pipelines.dependency_graph(nodes, groups)
    catch
        return nothing
    end
    n_nodes = length(nodes)
    ids = Pipelines.get_id.(nodes)
    group_names = collect(String, keys(groups))
    function allowed(vertex)
        free = findall(==(typemax(Int)), gdistances(graph, vertex))
        return (;
            nodes = String[ids[i] for i in free if i <= n_nodes],
            groups = String[group_names[i - n_nodes] for i in free if i > n_nodes],
        )
    end
    return (;
        nodes = [allowed(i) for i in 1:n_nodes],
        groups = Dict(name => allowed(n_nodes + j) for (j, name) in enumerate(group_names)),
    )
end

"""
    build_failure(nodes, groups, exception)

The failure envelope for a document that could not be built — `failure_report`, with a loop
named when that is what stopped it. Asked of the graph rather than read off the exception's
text: a loop is there or it is not, whatever Graphs.jl chooses to call it. Anything that goes
wrong while looking (two nodes with one id make `dependency_graph` itself throw) leaves the
plain report, which already carries that sentence.
"""
function build_failure(nodes::AbstractVector, groups::AbstractDict, exception::Exception)
    report = failure_report(:pipeline, exception)
    isempty(report.issues) || return report
    loops = try
        loop_issues(nodes, groups)
    catch
        return report
    end
    isempty(loops) && return report
    return (; report..., errors = [issue.message for issue in loops], issues = loops)
end

"""
    model_issues(repository, pipeline, table; schema::Union{AbstractString, Nothing} = nothing) -> Vector

For each streamliner card of a built `pipeline`, whether its model can be built for what its
funnel feeds it, sized from `table`: one error at the card's `model` for each that cannot. Asked
by the probe, so Confirm turns the card red before a run trains anything, and by a run before it
trains.
"""
function model_issues(repository, pipeline, table::AbstractString; schema::Maybe{AbstractString} = nothing)
    issues = []
    for (i, node) in enumerate(pipeline.nodes)
        card = Pipelines.get_card(node)
        card isa Pipelines.StreamlinerCard || continue
        # Only a model that does not fit its funnel is this check's to say. Anything else that
        # stops it building is left to the run, which reports every failure, rather than turning
        # a probe into an answer the form cannot render.
        issue = try
            Pipelines.model_issue(repository, card, table; schema)
        catch exception
            exception isa Exception || rethrow()
            # TODO: do we really want to use `@error` here?
            @error "could not check whether the model of node $(i - 1) fits its funnel" exception =
                (exception, catch_backtrace())
            nothing
        end
        isnothing(issue) && continue
        push!(
            issues, (;
                pointer = "/nodes/$(i - 1)/card/model", reason = "model", severity = "error",
                found = nothing, allowed = nothing, missing = String[], related = String[],
                message = issue.message,
            )
        )
    end
    return issues
end

"""
    validate_card(spec)

Check one card against its own schema, without resolving a document.

The targeted counterpart to `probe-pipeline`. A form editing a single card needs to know whether
that card is answerable — has a method been chosen, are the inputs named — and none of that
depends on the other cards. Asking the whole document costs a graph walk and answers about the
first failing card rather than this one.

Takes the same vocabularies `get-card-ir` does, because the schema a card is checked against is
built from them: a column that does not exist is a schema failure only if the server knows which
columns do. `base` is where the card sits in the document, so the pointers come back
document-relative and the client reads them exactly as it reads the probe's.

What it cannot answer stays with the probe: unproduced references, duplicate ids, cycles — every
question that needs the other cards.

It is the one method that answers a `valid` flag next to the `issues`: asking whether a card is
valid is its whole question. The document methods carry no such flag — they accept a document by
answering and refuse it with an error.
"""
function validate_card(spec::AbstractDict)
    maybe_strings(key)::Maybe{Vector{String}} = get(spec, key, nothing)
    variable_config = Pipelines.VariableConfig(
        nodes = maybe_strings("nodes"),
        groups = maybe_strings("groups"),
        cols = maybe_strings("cols"),
    )
    issues = Pipelines.card_issues(
        spec["card"], variable_config; base = get(spec, "base", "")
    )
    # An unknown card type has no schema to build, and a malformed request has no card. Both
    # are faults of what was sent, so they answer in the same envelope as everything else.
    return function ()
        return (; valid = isempty(issues), issues)
    end
end

"""
    empty_group_issues(groups)

One `pipeline`-kind issue per group that names no columns.

A group with an empty selector list is a legal document — `weather = []` constructs — and it
resolves to zero columns, so a card reading it is built with no inputs and dies inside the card
constructor with `UndefKeywordError: keyword argument args not assigned`. That message names the
implementation, not the mistake. Checked here, before the
pipeline is built, because the group API keeps no provenance from a resolved column list back to
the group that produced it: by the time construction fails, which group was empty is no longer
knowable. Reported by the probe and by the run alike, in the same shape as a schema failure, so a
form addresses the group rather than printing a sentence above the page.
"""
function empty_group_issues(groups::AbstractDict)
    return [
        (;
            pointer = "/groups/" * Pipelines.escape_pointer(String(name)),
            reason = "empty",
            severity = "error",
            found = nothing,
            allowed = nothing,
            missing = String[],
            related = String[],
            message = "group `$(name)` has no columns",
        )
            for (name, items) in pairs(groups) if items isa AbstractVector && isempty(items)
    ]
end

"""
    from_id_issues(registry, train::Bool, from_id, from::Maybe{RunRecord}) -> Vector

The run whose weights this one uses. With a registry, an evaluation without training names it:
there are none in the request otherwise. When named, a store must be set to load its weights
(reason `store`), and `from`, what the registry recorded of it, must say it was trained (reason
`missing` when it does not, or the registry does not know the run). `registry` is only asked
whether it is set: the record was fetched once, with the request.
"""
function from_id_issues(registry, train::Bool, from_id, from::Maybe{RunRecord})
    if isnothing(from_id)
        (train || isnothing(registry)) && return []
        return [
            issue(;
                pointer = "/from_id", reason = "required", severity = "error", missing = ["from_id"],
                message = "an evaluation names the run to take the weights from (`from_id`)",
            ),
        ]
    end
    if isnothing(STORE[])
        return [
            issue(;
                pointer = "/from_id", reason = "store", severity = "error", found = from_id,
                message = "run $(from_id) was named, but no store is set to load its weights",
            ),
        ]
    end
    !isnothing(from) && from.trained && return []
    return [
        issue(;
            pointer = "/from_id", reason = "missing", severity = "error", found = from_id,
            message = "no trained run has id $(from_id)",
        ),
    ]
end

"""
    from_id_key_issues(from_id, from::Maybe{RunRecord}, key::Maybe{LoadRecord}) -> Vector

A warning when `from`, the run named by `from_id`, read rows keyed by other columns than this
load's: its predictions are still made, but whoever joins them back must use this load's key.
"""
function from_id_key_issues(from_id, from::Maybe{RunRecord}, key::Maybe{LoadRecord})
    isnothing(from) && return []
    trained = from.key_columns
    current = isnothing(key) ? String[] : key.key_columns
    trained == current && return []
    name(cols) = isempty(cols) ? "no key" : join(cols, ", ")
    return [
        issue(;
            pointer = "/from_id", reason = "key_columns", severity = "warning", found = trained,
            message = "run $(from_id) read rows keyed by $(name(trained)); this load is keyed by $(name(current))",
        ),
    ]
end

"""
    overwrite_warnings(pipeline, cols)

A warning per node whose outputs replace a column that already exists — in the source, or emitted
by an earlier node.

`rescale TEMP suffix = "rescaled"` against a source that already holds `TEMP_rescaled` is accepted
at every layer and silently replaces the column. Overwriting can be meant, so
`severity = "warning"`: the document is still accepted and the run is
allowed; the form shows it on the card. Nodes are walked in document order, so the later of two
cards emitting the same name is the one warned, and a name is compared against everything that
exists *before* the node runs.
"""
function overwrite_warnings(pipeline, cols::AbstractVector)
    seen = Set{String}(cols)
    warnings = []
    for (i, node) in enumerate(pipeline.nodes)
        outputs = Pipelines.get_node_outputs(node)
        clashing = [name for name in outputs if name in seen]
        if !isempty(clashing)
            push!(
                warnings, (;
                    pointer = "/nodes/$(i - 1)/card",
                    reason = "overwrites",
                    severity = "warning",
                    found = nothing,
                    allowed = nothing,
                    missing = String[],
                    related = String[],
                    message = join(("`$(name)` already exists and will be replaced" for name in clashing), "; "),
                )
            )
        end
        union!(seen, outputs)
    end
    return warnings
end

"""
    execute_pipeline(spec; train::Bool)

Run an authored document. Takes the **group dialect** — `{filters, nodes, groups}`, with
selector-form variable fields — which is what the UI authors and what ExperimentTracking stores.

This route also takes the flat `{filters, cards}` shape, which it accepted before groups existed.
Both are kept: the UI authors the group dialect, and the group vocabulary is what its variable
picker exists to write.

## Probing before evaluation

Resolve a document without running it: which columns each node consumes and emits, and any it
references that nothing produces.

Construction is the cheap half of `execute-pipeline` — it resolves the group vocabulary and
validates against the schema — so a probe costs a graph walk and the source table's column names.
A streamliner card adds a check that its model can be built for its funnel: the table's column
types, one count per categorical column it names, and the model built once (`model_issues`).
Nothing is trained or materialised, so this is safe to call on every edit.

Every way a document can be malformed is refused with a structured error rather than a bare
failure: a probe that answers 500 tells a form nothing it can render. Two nodes with no `id`, for
instance, both resolve to `""` and the dependency graph rejects them as duplicates — an
`ArgumentError` that comes back with the document's issues like any schema failure.

Construction is pure document processing, so anything it raises is a fact about the document and
belongs in the response.

A schema failure additionally comes back as `issues` — a JSON Pointer into the document, the
failing keyword, and what would have been accepted — which is the vehicle a form needs to
address the offending control rather than print a sentence above it.
"""
function execute_pipeline(spec::AbstractDict; train::Bool)
    src, dst = TableConfig(table = "source", id_var = ID_VAR[]), TableConfig(table = "selection", id_var = ID_VAR[])
    filters = Filter.(get(spec, "filters", []))
    select = SelectData(source = src, destination = dst, selection = SelectionConfig(; filters))
    from_id = get(spec, "from_id", nothing)
    # A run named by `from_id` lends its pipeline with its weights: sent without one, the run uses
    # it; sent with one, the probe holds the two to be the same. Never its filters, which select
    # the rows it trained on, not the rows this run is for. This is the request's one registry
    # lookup: the probe and the run check `from_id` against it.
    from = isnothing(from_id) ? nothing : run_record(REGISTRY[], from_id)
    sent = haskey(spec, "nodes")
    run = RunPipeline(;
        table = dst, proxy = src, pipeline = sent || isnothing(from) ? PipelineConfig(spec) : from.pipeline,
        train, from_id, destination = get(spec, "destination", nothing), from,
    )
    select_thunk, pipeline_thunk = get_thunk(select), get_thunk(run)
    probe = DashiBase.probe(pipeline_thunk)
    return ProbedThunk(probe) do
        # Issued only when the run starts: the probe builds this request on every edit.
        run_id = issue_run_id(REGISTRY[])
        select_thunk()
        result = pipeline_thunk(run_id)
        # What the run's rows were loaded from, for the registry: kept on the table, so a restart
        # keeps it too.
        load = read_load_record(REPOSITORY[], src)
        write_run_outputs(run, dst, output_columns(load, probe), load)
        record_run(REGISTRY[], run_id, select, run, probe, result, load)
        return result
    end
end

"""
    output_columns(load::Maybe{LoadRecord}, probe) -> Vector{String}

The columns a run's outputs are written with: the load's key, the columns the pipeline read and
those it wrote. Rows are found by their key outside DashiBoard, so the row id, which means nothing
outside this table, only stands in for a missing key.
"""
function output_columns(load::Maybe{LoadRecord}, probe)
    key_columns = isnothing(load) ? String[] : load.key_columns
    cols = union(key_columns, probe.source_vars, probe.output_vars)
    return isempty(key_columns) ? union!(cols, [ID_VAR[]]) : cols
end

"""
    is_file_destination(destination, load::Maybe{LoadRecord}) -> Bool

Whether a run's `destination` is a file in the data directory: a run on files writes a file,
unless its destination names a `database`; a run on a source writes a table where the source is,
which the store alone knows.
"""
is_file_destination(destination::AbstractDict, load::Maybe{LoadRecord}) =
    !haskey(destination, "database") && (isnothing(load) || isnothing(load.source))

"""
    output_destination(destination, load::Maybe{LoadRecord}) -> Maybe{StringDict}

Where a run writes its outputs: `nothing` when it names none, and otherwise `destination` as the
store is given it, a file's `"destination"` resolved to its absolute path in the data directory.
The request names a file by its path relative to the data directory, with `overwrite` beside it.

Refused, as a `RefusedError` with one issue at `/destination`, with the reasons of
[`writable_destination`](@ref) (`reserved`, `outside`, `exists`), `format` for a file a load could
not read back (see [`table_format`](@ref)), and `store` when no store is set to write it. Asked by
the probe and again by the run, just before it writes.
"""
function output_destination(destination::Maybe{AbstractDict}, load::Maybe{LoadRecord})
    isnothing(destination) && return nothing
    # A run that names no destination exports nothing.
    isempty(get(destination, "destination", "")) && return nothing
    if isnothing(STORE[])
        message = "a destination was named, but no store is set to write it"
        throw(RefusedError([issue(; pointer = "/destination", reason = "store", severity = "error", message)]))
    end
    is_file_destination(destination, load) || return StringDict(destination)
    full = writable_destination(
        destination, data_directory();
        what = "the data directory", field = "destination", pointer = "/destination",
        check = table_format("/destination"),
    )
    return merge(StringDict(destination), StringDict("destination" => full))
end

"""
    write_run_outputs(run::RunPipeline, table::TableConfig, cols, load::Maybe{LoadRecord})

Write `cols` of the run's `table` to its destination, through the store's [`write_outputs`](@ref).
The run itself succeeded, so a failure here answers as its own kind, `export`.
"""
function write_run_outputs(run::RunPipeline, table::TableConfig, cols::AbstractVector, load::Maybe{LoadRecord})
    try
        destination = output_destination(run.destination, load)
        isnothing(destination) && return
        is_file_destination(destination, load) && mkpath(dirname(destination["destination"]))
        write_outputs(STORE[], REPOSITORY[], table, cols, destination, load)
    catch exception
        exception isa Exception || rethrow()
        @error "the run succeeded, but its outputs could not be written" exception = (exception, catch_backtrace())
        throw_failure(:export, exception)
    end
    return
end

"""
    record_run(registry, run_id, select::SelectData, run::RunPipeline, probe, result::Result, load::Maybe{LoadRecord})

Record a finished run with [`log_eval`](@ref). It is recorded as trained only if it trained and
a store kept its weights, as a later run naming it loads them from the store. The run itself
succeeded, so a failure here answers as its own kind, `record`.
"""
function record_run(registry, run_id, select::SelectData, run::RunPipeline, probe, result::Result, load::Maybe{LoadRecord})
    try
        trained = run.train && !isnothing(STORE[])
        log_eval(registry, run_id, select, run, probe, result, load; trained)
    catch exception
        exception isa Exception || rethrow()
        @error "run $(run_id) succeeded, but the registry could not record it" exception = (exception, catch_backtrace())
        throw_failure(:record, exception)
    end
    return
end

"""
    get_run(spec)

The `get-run` route: what the registry recorded of run `spec["run_id"]`, as
`{run_id, nodes, groups, filters, key_columns, trained, from}`, for a client to show what an id it
kept refers to. An id the registry does not know, or a server without one, is refused.
"""
function get_run(spec::AbstractDict)
    run_id = spec["run_id"]
    record = run_record(REGISTRY[], run_id)
    isnothing(record) && throw(ArgumentError("no run has id $(run_id)"))
    (; pipeline, filters, key_columns, trained, from) = record
    return () -> StringDict(
        "run_id" => run_id, "nodes" => pipeline.nodes, "groups" => pipeline.groups,
        "filters" => filters, "key_columns" => key_columns, "trained" => trained, "from" => from,
    )
end

evaluate_pipeline(spec::AbstractDict) = execute_pipeline(spec; train = false)

train_evaluate_pipeline(spec::AbstractDict) = execute_pipeline(spec; train = true)

struct Sorter
    colname::String
    sort::SQLNode
end

const ASC_DICT = Dict("asc" => Asc(), "desc" => Desc())

Sorter(d::AbstractDict) = Sorter(d["colId"], ASC_DICT[d["sort"]])

const FLOATY_SQL_TYPES = ("FLOAT", "DOUBLE")

function finite_or_null(name, type)
    return name => type in FLOATY_SQL_TYPES ? Fun.case(Fun.isfinite(Get(name)), Get(name)) : Get(name)
end

"""
    finite_projection(repository, table)

`Select` every column of `table`, with each floating-point column replaced by
`CASE WHEN isfinite(col) THEN col END`.

DuckDB's JSON writer emits bare `NaN` and `Infinity`, which are not JSON, so a page of a z-scored
constant column is unreadable to the browser. The cast happens in
SQL so the page is written once and never post-processed as text. Column types come from
`information_schema`, which is a catalogue lookup — not a pass over the table.

It changes how those rows sort: a non-finite value reaches the sort as `NULL` — last under `ASC`
in DuckDB — rather than as the `NaN` it used to be.
"""
function finite_projection(repository, table::AbstractString)
    args = [finite_or_null(name, type) for (; name, type) in DuckDBUtils.coltypes(repository, table)]
    return Select(; args)
end

function fetch_data(spec::AbstractDict)
    table = spec["processed"] ? "selection" : "source"
    ns = Set{String}(colnames(REPOSITORY[], table))
    limit::Int, offset::Int = spec["limit"], spec["offset"]
    sort_model::Vector = get(spec, "sortModel", [])
    sorters = Sorter.(sort_model)
    sorter_nodes = [Get(s.colname) |> s.sort for s in sorters if s.colname in ns]

    return function (path)
        q = From(table) |> finite_projection(REPOSITORY[], table) |>
            Order(by = sorter_nodes) |> Limit(; limit, offset)
        export_table(
            REPOSITORY[], q, path;
            format = "json", array = true,
            use_tmp_file = false
        )

        nrows = DBInterface.execute(
            to_nrow,
            REPOSITORY[],
            From(table) |> Group() |> Select("Count" => Agg.count())
        )

        writer = Writer(pre = "{\"values\":", post = string(",\"length\":", nrows, "}"))
        headers = ["Content-Type" => "application/json", "Content-Length" => content_length(writer, path)]

        return headers, writer
    end
end

function get_processed_data(::AbstractDict)
    # The name the download is saved under, whose extension says how it is written.
    filename = "processed-data.csv"
    return function (path)
        # TODO add required format as request parameter
        # TODO: validation should be outside callable
        export_thunk = ExportData(;
            table = TableConfig(table = "selection", id_var = ID_VAR[]),
            options = DataIngestion.writer_options(filename), destination = path
        ) |> get_thunk
        export_thunk()
        content_type = "text/csv"
        writer = Writer()
        # `attachment` because browsers ignore a link's `download` across origins.
        headers = [
            "Content-Type" => content_type,
            "Content-Length" => content_length(writer, path),
            "Content-Disposition" => "attachment; filename=\"$(filename)\"",
        ]
        return headers, writer
    end
end
