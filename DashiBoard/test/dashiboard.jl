using HTTP, DataIngestion, Pipelines, JSON, DBInterface, DataFrames
using DashiBase: apply_handlers, JSONRequest, DashiBase
using ZipArchives: ZipReader, zip_names, zip_readentry
using TOML: TOML
using Sockets: Sockets
using Base.ScopedValues: @with
using StreamlinerCore: StreamlinerCore
using DashiBoard, Test, Downloads

module Validated
    using StructUtils: @kwarg
    using DashiBase: DashiBase
    using DashiBoard: DashiBoard

    # A struct whose own `get_thunk` does something beyond the trivial
    # pass-through, so `get_thunk(::Type{T}, spec)` can be checked to forward to it.
    @kwarg struct DoubleOrDie
        n::Int
    end
    DashiBase.@constructible DoubleOrDie
    function DashiBoard.get_thunk(d::DoubleOrDie)
        d.n < 0 && error("n must be non-negative")
        return d.n * 2
    end
end

# A model whose building fails for a reason that has nothing to do with sizes.
struct BoomSpec end
BoomModel(::AbstractDict) = BoomSpec()
StreamlinerCore.instantiate(::BoomSpec, templates) = error("boom")

# Add trivial card
Pipelines._train(wc::WildCard{:trivial}, t, id_var) = nothing
function (wc::WildCard{:trivial})(model, t, id_var)
    id = t[id_var]
    nrows = length(id)
    return Dict(id_var => id, (k => zeros(nrows) for k in wc.outputs)...)
end
settings = Pipelines.WildCardSettings(
    needs_order = false,
    needs_targets = false,
    allows_partition = false,
    allows_weights = false
)
Pipelines.register_wild_card(:trivial, "Trivial"; settings)

@testset "root_causes" begin
    # Pipelines evaluates nodes as tasks, so every runtime failure reaches the handler wrapped in
    # `TaskFailedException` — twice over, in practice. `showerror` on the wrapper prints the
    # scheduler's stacktrace and not one word about what actually went wrong, which is what a user
    # was being shown.
    wrapped = try
        t = Threads.@spawn error("the real problem")
        wait(t)
    catch exception
        exception
    end
    @test occursin("the real problem", sprint(showerror, only(DashiBoard.root_causes(wrapped))))

    # Nested, which is the shape the pipeline actually produces.
    twice = try
        outer = Threads.@spawn begin
            inner = Threads.@spawn error("buried")
            wait(inner)
        end
        wait(outer)
    catch exception
        exception
    end
    @test occursin("buried", sprint(showerror, only(DashiBoard.root_causes(twice))))

    # Several tasks failing at once are several messages, not one chosen arbitrarily.
    many = CompositeException([ErrorException("first"), ErrorException("second")])
    @test [sprint(showerror, e) for e in DashiBoard.root_causes(many)] ==
        ["first", "second"]

    # Anything else is its own root cause.
    plain = ArgumentError("as is")
    @test only(DashiBoard.root_causes(plain)) === plain
end

@testset "to_json and non-finite floats" begin
    # `JSON.json` refuses NaN and Inf, which a run produces honestly — the z-score of a constant
    # column — so they go out as `null`, what every JSON client reads as "no value".
    str = DashiBoard.to_json((; a = [1.0, NaN, Inf, -Inf], b = Dict("x" => NaN)))
    d = JSON.parse(str)
    @test !occursin("NaN", str) && !occursin("Infinity", str)
    @test d["a"] == [1.0, nothing, nothing, nothing]
    @test d["b"]["x"] === nothing
end

@testset "get_thunk" begin
    # `T(spec)` constructs the struct from the dict; once built, a plain `ValidatedCallable`
    # with no override of its own goes through the trivial `get_thunk(x::ValidatedCallable)`
    # case unchanged.
    spec = Dict(
        "files" => Dict("files" => ["a.csv"]),
        "table" => Dict("table" => "t", "id_var" => "id"),
    )
    built = DashiBoard.get_thunk(DashiBoard.LoadFiles, spec)
    @test built isa DashiBoard.LoadFiles
    @test built.files.files == ["a.csv"]
    @test built.table.table == "t" && built.table.id_var == "id" && isnothing(built.table.schema)

    # A type with its own `get_thunk` is dispatched to that method, not the trivial case.
    @test DashiBoard.get_thunk(Validated.DoubleOrDie, Dict("n" => 21)) == 42
    @test_throws ErrorException DashiBoard.get_thunk(Validated.DoubleOrDie, Dict("n" => -1))

    # A spec that fails to construct `T` fails there, before `get_thunk` is even reached:
    # this two-argument method adds no catching of its own (that happens further out, in
    # `DashiBase.validate_method`).
    @test_throws Exception DashiBoard.get_thunk(DashiBoard.LoadFiles, Dict("files" => Dict("files" => String[])))
end

# A plugin's store and registry, kept in memory.
struct MemoryStore <: DashiBoard.AbstractStore
    weights::Dict{Tuple{Int64, Int64}, Any}
end
function DashiBoard.save_weights(s::MemoryStore, id, nodes)
    for (i, n) in enumerate(nodes)
        s.weights[(id, i)] = (Pipelines.get_model(n), Pipelines.get_state(n))
    end
end
function DashiBoard.load_weights!(s::MemoryStore, id, nodes)
    for (i, n) in enumerate(nodes)
        model, state = s.weights[(id, i)]
        Pipelines.set_model!(n, model)
        Pipelines.set_state!(n, state)
    end
end
DashiBoard.source_reader(::MemoryStore, source) = "(SELECT range + 1 AS x FROM range($(source["rows"])))"
# A file destination, written as DashiBoard writes a table; this store keeps no other.
function DashiBoard.write_outputs(::MemoryStore, repo, table, cols, destination, load)
    path = destination["target"]
    DashiBoard.ExportData(; table, destination = path, options = DashiBoard.DataIngestion.writer_options(path), cols)()
    return
end

# `lookups` counts the `run_record` calls, which a request makes once.
mutable struct Recorder <: DashiBoard.AbstractRegistry
    issued::Int64
    log::Vector{Any}
    fail::Bool
    lookups::Int64
end
DashiBoard.issue_run_id(r::Recorder) = r.issued += 1
# What each run recorded, as `run_record` answers it, and the record of the load it read.
const RUN_RECORDS = Dict{Int64, DashiBoard.RunRecord}()
const RUN_LOADS = Dict{Int64, Any}()
function DashiBoard.run_record(r::Recorder, id)
    r.lookups += 1
    return get(RUN_RECORDS, id, nothing)
end
function DashiBoard.log_eval(r::Recorder, id, select, run, probe, result, load; trained)
    r.fail && error("the registry is down")
    isnothing(load) && error("the table has no load record; reload it")
    RUN_LOADS[id] = load
    RUN_RECORDS[id] = DashiBoard.RunRecord(;
        run.pipeline, result.key_columns, trained, from = run.from_id,
    )
    push!(r.log, (:eval, id))
end

mktempdir() do ws
    pipeline_dir = joinpath(ws, "pipeline") |> mkdir
    filter_dir = joinpath(ws, "filter") |> mkdir
    data_dir = joinpath(ws, "data") |> mkdir

    Downloads.download(
        "https://raw.githubusercontent.com/jbrownlee/Datasets/master/pollution.csv",
        joinpath(data_dir, "pollution.csv")
    )

    # Fixtures for the file routes: one of each kind, a JSON that is a real table, a JSON that
    # does not parse, and hidden entries — all in the directory the server is launched on.
    cards_doc = Dict("nodes" => [Dict("id" => "r", "card" => Dict("type" => "rescale"))], "groups" => Dict{String, Any}())
    write(joinpath(pipeline_dir, "cards.json"), JSON.json(cards_doc))
    write(joinpath(pipeline_dir, "cards.toml"), "groups = {}\n[[nodes]]\nid = \"r\"\n[nodes.card]\ntype = \"rescale\"\n")
    write(joinpath(filter_dir, "filters.json"), JSON.json(Dict("numerical" => Dict("TEMP" => Dict("min" => 0, "max" => 1)), "categorical" => Dict{String, Any}())))
    mkdir(joinpath(data_dir, "sub"))
    write(joinpath(data_dir, "sub", "table.json"), JSON.json([Dict("a" => 1), Dict("a" => 2)]))
    write(joinpath(ws, "broken.json"), "{ not json")
    write(joinpath(pipeline_dir, ".hidden.json"), JSON.json(cards_doc))
    mkdir(joinpath(pipeline_dir, ".cache"))
    write(joinpath(pipeline_dir, ".cache", "cards.json"), JSON.json(cards_doc))

    pipeline_config = JSON.parsefile(joinpath(@__DIR__, "static", "pipeline.json"))

    repo = DashiBoard.REPOSITORY[]
    DataIngestion.load_files(repo, [abspath(data_dir, "pollution.csv")])

    filters = DataIngestion.Filter.(pipeline_config["filters"])
    DataIngestion.select(repo, filters)

    cards = Pipelines.Card.(pipeline_config["cards"])
    Pipelines.train_evaljoin!(repo, Pipelines.Node.(cards), "selection", "No")

    static_directory = joinpath(@__DIR__, "..", "..", "static")
    model_dir = joinpath(static_directory, "model")
    training_dir = joinpath(static_directory, "training")

    # Pipelines' directories have no default: unset, they read as the working directory.
    @testset "pointers" begin
        @test DashiBoard.pointer(:model) == abspath(".")
        @test_throws ArgumentError DashiBoard.pointer(:nowhere)
    end

    handlers, stream_handlers, probe_handlers, scope = DashiBoard.get_handlers(
        ws;
        data_dir,
        pipeline_dir,
        filter_dir,
        model_dir,
        training_dir
    )

    roundtrip(x) = JSON.parse(JSON.json(x))

    function post(method, params)
        req = JSONRequest(; method, params, id = 0)
        return roundtrip(apply_handlers(handlers, req; scope))
    end

    function post(method, params, path)
        req = JSONRequest(; method, params, id = 0)
        res = apply_handlers(stream_handlers, req, path; scope)
        return if res isa Tuple
            headers, writer = res
            io = IOBuffer()
            writer(io, path)
            bytes = take!(io)
            roundtrip(headers), bytes
        else
            roundtrip(res), nothing
        end
    end

    function post_probe(method, params)
        req = JSONRequest(; method, params, id = 0)
        return roundtrip(apply_handlers(probe_handlers, req; scope))
    end

    only_error(metadata::AbstractDict) = only(metadata["errors"])

    # A pipeline downloads as a workspace: the document, the configurations it names, and
    # which extensions it needs.
    @testset "bundle" begin
        path = joinpath(ws, "bundle.zip")

        fit = Dict(
            "id" => "fit", "card" => Dict(
                "type" => "streamliner", "model" => Dict("type" => "dense", "features" => 2),
                "training" => Dict("type" => "batched", "iterations" => 1),
                "funnel" => Dict("order_by" => [Dict("cols" => "No")], "inputs" => [Dict("cols" => "TEMP")], "targets" => [Dict("cols" => "PRES")]),
            )
        )
        doc = Dict("nodes" => [fit], "groups" => Dict{String, Any}())
        filters = Dict("numerical" => Dict("TEMP" => Dict("min" => 0, "max" => 1)), "categorical" => Dict{String, Any}())
        resp, bytes = post("bundle-pipeline", Dict("name" => "mine", "cards" => doc, "filters" => filters), path)
        @test resp["result"]["Content-Type"] == "application/zip"
        @test resp["result"]["Content-Length"] == string(length(bytes))
        @test occursin("mine.zip", resp["result"]["Content-Disposition"])

        # A name outside ASCII travels in the form a header can carry.
        accented, _ = post("bundle-pipeline", Dict("name" => "prova è", "cards" => doc), path)
        @test occursin("filename*=UTF-8''prova%20%C3%A8.zip", accented["result"]["Content-Disposition"])

        zip = ZipReader(bytes)
        @test sort(zip_names(zip)) == [
            "Project.toml",
            "dashiboard.toml",
            "filter/mine.json",
            "model/dense.toml",
            "pipeline/mine.json",
            "training/batched.toml",
        ]
        @test JSON.parse(zip_readentry(zip, "pipeline/mine.json", String)) == doc
        @test zip_readentry(zip, "model/dense.toml", String) == read(joinpath(model_dir, "dense.toml"), String)
        # Nothing here came from an extension, so none is named.
        @test TOML.parse(zip_readentry(zip, "dashiboard.toml", String)) == Dict("extensions" => Dict())
        @test zip_readentry(zip, "Project.toml", String) == read(Base.active_project(), String)

        _, bytes = post("bundle-pipeline", Dict("name" => "mine", "cards" => doc), path)
        @test !("filter/mine.json" in zip_names(ZipReader(bytes)))

        # A configuration the document names but the directory lacks is a pointed issue.
        missing_conf = deepcopy(doc); missing_conf["nodes"][1]["card"]["model"]["type"] = "nosuch"
        refused, _ = post("bundle-pipeline", Dict("name" => "mine", "cards" => missing_conf), path)
        report = refused["error"]["data"]
        @test only(report["issues"])["pointer"] == "/nodes/0/card/model/type"

        # Whatever else goes wrong is said in the same envelope, never a bare failure: a name
        # that cannot be a file's, a configuration named outside its folder, a request with
        # no document.
        for name in ("run:2", "../up", "a/b", "", "quo\"te")
            bad, _ = post("bundle-pipeline", Dict("name" => name, "cards" => doc), path)
            @test haskey(bad, "error")
        end

        outside = deepcopy(doc); outside["nodes"][1]["card"]["model"]["type"] = "../training/batched"
        bad, _ = post("bundle-pipeline", Dict("name" => "mine", "cards" => outside), path)
        @test haskey(bad, "error")

        bad, _ = post("bundle-pipeline", Dict("name" => "mine"), path)
        @test haskey(bad, "error")
    end

    # With a provenance table, the bundle names exactly the extensions the document uses.
    @testset "bundle names its extensions" begin
        fit = Dict(
            "id" => "fit", "card" => Dict(
                "type" => "streamliner", "model" => Dict("type" => "dense", "features" => 2),
                "training" => Dict("type" => "batched", "iterations" => 1),
                "funnel" => Dict(
                    "order_by" => [Dict("cols" => "No")], "inputs" => [Dict("cols" => "TEMP")], "targets" => [Dict("cols" => "PRES")],
                    "input_transforms" => Dict("TEMP" => "log")
                ),
            )
        )
        doc = Dict("nodes" => [fit], "groups" => Dict{String, Any}())
        @with(
            DashiBoard.EXTENSIONS => Dict(
                "Fake" => DashiBoard.ExtensionConfig(is_plugin = true),
                "Other" => DashiBoard.ExtensionConfig(is_plugin = true)
            ),
            DashiBoard.EXTENSION_OF => Dict("model:basic" => "Fake", "transform:sqrt" => "Other"),
            Pipelines.MODEL_DIR => model_dir, Pipelines.TRAINING_DIR => training_dir,
            begin
                @test DashiBoard.needed_extensions(doc) == ["Fake"]
                # A funnel contributes its type and its transforms, nothing else.
                entries = DashiBoard.registry_entries(doc)
                @test "funnel:" in entries && "transform:log" in entries
                @test !any(startswith("loader:"), entries)
                # Not only the architecture: a layer, a loss or an optimizer a configuration
                # names may come from an extension too, and the pipeline needs it as much.
                for entry in ("layer:dense", "sigma:relu", "metric:mse", "aggregator:mean", "optimizer:Adam", "device:cpu")
                    @with DashiBoard.EXTENSION_OF => Dict(entry => "Other") begin
                        @test DashiBoard.needed_extensions(doc) == ["Other"]
                    end
                end
                path = joinpath(ws, "buffer_bundle.zip")
                DashiBoard.bundle_pipeline(Dict("cards" => doc, "name" => "x"))(path)
                toml = TOML.parse(zip_readentry(ZipReader(read(path)), "dashiboard.toml", String))
                # The entry as the workspace file gives it, its `options` included.
                @test toml == Dict("extensions" => Dict("Fake" => Dict("is_plugin" => true, "options" => Dict())))
            end
        )
    end

    @testset "files" begin
        # The listing names every file the UI may pick, with what it is. A JSON is told from
        # a table by content, so the kind survives a rename; what does not parse, what is
        # hidden and what is neither table nor document are not listed.
        listed = post("list-files", Dict())["result"]
        # With everything at the root, there is no folder to name.
        @test listed["folders"] == Dict("table" => "data", "cards" => "pipeline", "filters" => "filter")
        @test [(f["path"], f["kind"]) for f in listed["files"]] == [
            ("cards.json", "cards"),
            ("cards.toml", "cards"),
            ("filters.json", "filters"),
            ("pollution.csv", "table"),
            (joinpath("sub", "table.json"), "table"),
        ]

        # A path outside the data directory is a failure envelope, not a read.
        escaped = post("load-files", Dict("files" => ["../pollution.csv"]))
        @test occursin("outside the data directory", escaped["error"]["data"] |> only_error)

        params = JSON.parsefile(joinpath(@__DIR__, "static", "load.json"))
        resp = post("load-files", params)
        summaries = resp["result"]["summaries"]
        @test summaries[end - 1]["name"] == "Ir"
        @test summaries[end]["name"] == "_id"
        @test isempty(resp["result"]["issues"])
    end

    # Rows are numbered by the key, whatever order the file has them in; a key that does not
    # identify every row loads anyway, with a warning per shortfall, counted.
    @testset "key_columns" begin
        write(joinpath(data_dir, "keys.csv"), "k,g\n3,x\n1,x\n2,y\n,y\n")
        write(joinpath(data_dir, "reserved.csv"), "_id,a\n1,2\n")
        try
            numbered() = DBInterface.execute(DataFrame, repo, "SELECT k, _id FROM source ORDER BY _id")
            resp = post("load-files", Dict("files" => ["keys.csv"], "key_columns" => "k"))
            @test isequal(numbered().k, [1, 2, 3, missing])
            null = only(resp["result"]["issues"])
            @test (null["pointer"], null["reason"], null["found"]) == ("/key_columns", "null", 1)
            # The table keeps its load: key, counts and the files it was read from.
            record = DashiBoard.read_load_record(repo, DashiBoard.TableConfig(table = "source", id_var = "_id"))
            @test (record.key_columns, record.null, record.files) == (["k"], 1, [joinpath(data_dir, "keys.csv")])

            resp = post("load-files", Dict("files" => ["keys.csv"], "key_columns" => ["g", "k"]))
            @test isempty(filter(i -> i["reason"] == "ties", resp["result"]["issues"]))
            resp = post("load-files", Dict("files" => ["keys.csv"], "key_columns" => ["g"]))
            ties = only(resp["result"]["issues"])
            @test (ties["reason"], ties["found"], ties["severity"]) == ("ties", 2, "warning")

            # A source with a column named as the row id is refused before anything loads.
            refused = post("load-files", Dict("files" => ["reserved.csv"]))["error"]["data"]
            @test refused["kind"] == "load"
            @test (only(refused["issues"])["pointer"], only(refused["issues"])["reason"]) == ("/files", "reserved")
            # A key column the data does not have is refused as well, and the table keeps its last load.
            refused = post("load-files", Dict("files" => ["keys.csv"], "key_columns" => ["k", "kk"]))["error"]["data"]
            @test refused["kind"] == "load"
            missing_key = only(refused["issues"])
            @test (missing_key["pointer"], missing_key["reason"], missing_key["found"]) == ("/key_columns", "missing", ["kk"])
            @test DashiBoard.read_load_record(repo, DashiBoard.TableConfig(table = "source", id_var = "_id")).key_columns == ["g"]
        finally
            rm(joinpath(data_dir, "keys.csv"))
            rm(joinpath(data_dir, "reserved.csv"))
            # The testsets below run on the table loaded before this one.
            post("load-files", Dict("files" => ["pollution.csv"]))
        end
    end

    @testset "document and configurations" begin
        # Reading: JSON and TOML spell the same document; the kind asked for must be the kind
        # found; nothing outside the directory, nothing that is not there.
        from_json = post("read-document", Dict("path" => "pipeline/cards.json", "kind" => "cards"))
        from_toml = post("read-document", Dict("path" => "pipeline/cards.toml", "kind" => "cards"))
        @test from_json["result"]["document"]["nodes"][1]["id"] == "r"
        @test from_toml["result"]["document"]["nodes"][1]["card"]["type"] == "rescale"
        @test isempty(from_toml["result"]["document"]["groups"])

        wrong_kind = post("read-document", Dict("path" => "filter/filters.json", "kind" => "cards"))
        @test occursin("not a cards document", wrong_kind["error"]["data"] |> only_error)

        for path in ("../cards.json", joinpath(data_dir, "cards.json"))
            outside = post("read-document", Dict("path" => path, "kind" => "cards"))
            @test occursin("outside the workspace", outside["error"]["data"] |> only_error)
        end

        missing_file = post("read-document", Dict("path" => "nope.json", "kind" => "cards"))
        @test occursin("does not exist", missing_file["error"]["data"] |> only_error)

        unparsable = post("read-document", Dict("path" => "broken.json", "kind" => "cards"))
        @test haskey(unparsable, "error")

        # Writing: a document round-trips inside the directory; an existing file is kept
        # unless the author says replace; the shape must match the kind; JSON only.
        doc = from_json["result"]["document"]
        save(path, kind, overwrite) = post("write-document", Dict("path" => path, "kind" => kind, "document" => doc, "overwrite" => overwrite))
        saved = save("pipeline/sub/mine.json", "cards", false)
        @test saved["result"]["path"] == "pipeline/sub/mine.json"
        @test ("sub/mine.json", "cards") in [(f["path"], f["kind"]) for f in post("list-files", Dict())["result"]["files"]]
        @test post("read-document", Dict("path" => "pipeline/sub/mine.json", "kind" => "cards"))["result"]["document"] == doc

        @test occursin("already exists", save("pipeline/sub/mine.json", "cards", false)["error"]["data"] |> only_error)
        @test haskey(save("pipeline/sub/mine.json", "cards", true), "result")

        @test occursin("not a filters document", save("f.json", "filters", false)["error"]["data"] |> only_error)
        @test occursin("outside the workspace", save("../x.json", "cards", false)["error"]["data"] |> only_error)
        @test occursin(".json", save("x.toml", "cards", false)["error"]["data"] |> only_error)
        # A folder named on the way is made: a client that says where a file goes means it.
        @test haskey(save("new/folder/x.json", "cards", false), "result")
        @test isfile(joinpath(ws, "new", "folder", "x.json"))
        @test !isfile(joinpath(ws, "f.json"))

        # A model or a training configuration goes the same way, as TOML, checked for the
        # kind it is said to be.
        model_text = read(joinpath(model_dir, "dense.toml"), String)
        written = post("write-configuration", Dict("path" => "anywhere/m.toml", "kind" => "model", "text" => model_text))
        @test haskey(written, "result") && written["result"]["path"] == "anywhere/m.toml"
        back = post("read-configuration", Dict("path" => "anywhere/m.toml", "kind" => "model"))
        @test haskey(back, "result") && back["result"]["text"] == model_text && back["result"]["parsed"]["name"] == "basic"
        for (expected, path, kind, text) in (
                ("not a training", "t.toml", "training", model_text),
                (".toml", "m.json", "model", model_text),
                ("TOML", "m.toml", "model", "= not toml"),
                ("outside the workspace", "../m.toml", "model", model_text),
                ("already exists", "anywhere/m.toml", "model", model_text),
            )
            refused = post("write-configuration", Dict("path" => path, "kind" => kind, "text" => text))
            @test occursin(expected, refused["error"]["data"] |> only_error)
        end

        # The probe validates and stops: it writes nothing.
        probed = post_probe("write-configuration", Dict("path" => "probed.toml", "kind" => "model", "text" => model_text))
        @test haskey(probed, "result") && !isfile(joinpath(data_dir, "probed.toml"))

        # What the launcher reads and runs is not a client's to write: the workspace file names
        # packages the next launch installs and loads, and hidden folders hold its environment.
        planted = "[loss]\n[extensions]\nX = { url = \"https://example.org/X.jl\" }\n"
        for path in ("dashiboard.toml", "sub/dashiboard.toml", ".dashiboard/x.toml", "sub/.hidden/x.toml")
            refused = post("write-configuration", Dict("path" => path, "kind" => "model", "text" => planted, "overwrite" => true))
            @test haskey(refused, "error")
            @test !ispath(joinpath(data_dir, path))
        end
        @test haskey(save(".hidden/x.json", "cards", true), "error")
        @test !ispath(joinpath(data_dir, ".hidden"))

        # What each configuration name means, for a form to show beside the name.
        listed = post("list-configurations", Dict())
        @test [m["name"] for m in listed["result"]["model"]] == ["classifier", "dense"]
        dense = only(m for m in listed["result"]["model"] if m["name"] == "dense")
        @test dense["properties"][1]["key"] == "features"
        @test [t["name"] for t in listed["result"]["training"]] == ["batched"]
    end

    # The probe and a run ask whether each streamliner model can be built for its funnel, and
    # say so at the card's `model`. The served models all fit, so this uses its own.
    @testset "a model that cannot be built" begin
        mktempdir() do dir
            cp(joinpath(model_dir, "dense.toml"), joinpath(dir, "dense.toml"))
            write(
                joinpath(dir, "conv.toml"), """
                name = "basic"
                [components]
                model = [{ name = "conv", kernel = [3], pad = [1], features = { "-v" = "features" } }, { name = "conv", kernel = [3], pad = [1] }]
                [loss]
                name = "mse"
                agg = "mean"
                [[properties]]
                key = "features"
                type = "integer"
                """
            )
            fit(model) = Dict(
                "id" => "fit", "card" => Dict(
                    "type" => "streamliner", "model" => Dict("type" => model, "features" => 2),
                    "training" => Dict("type" => "batched", "iterations" => 1),
                    "funnel" => Dict("order_by" => [Dict("cols" => "No")], "inputs" => [Dict("cols" => "TEMP")], "targets" => [Dict("cols" => "PRES")]),
                )
            )
            cols = DataIngestion.summarize(repo, "selection")
            names = String[c.name for c in cols]
            built(model) = @with(
                Pipelines.MODEL_DIR => dir, Pipelines.TRAINING_DIR => training_dir,
                Pipelines.Pipeline([fit(model)], Dict{String, Any}(), names)
            )
            # A model that fails to build for another reason is not this check's to report:
            # the probe answers, and the run reports it as it reports any failure.
            write(
                joinpath(dir, "boom.toml"), """
                name = "boom"
                [components]
                model = []
                [loss]
                name = "mse"
                agg = "mean"
                """
            )
            boom_parser = Pipelines.default_parser(
                plugins = [StreamlinerCore.Parser(models = Dict{String, Any}("boom" => BoomModel))]
            )
            boom = @with(
                Pipelines.PARSER => boom_parser, Pipelines.MODEL_DIR => dir, Pipelines.TRAINING_DIR => training_dir,
                Pipelines.Pipeline([merge(fit("boom"), Dict("card" => merge(fit("boom")["card"], Dict("model" => Dict("type" => "boom")))))], Dict{String, Any}(), names)
            )
            @test isempty(@with(Pipelines.PARSER => boom_parser, DashiBoard.model_issues(repo, boom, "selection")))

            issue = only(DashiBoard.model_issues(repo, built("conv"), "selection"))
            @test issue.pointer == "/nodes/0/card/model"
            @test issue.reason == "model" && issue.severity == "error"
            @test isempty(DashiBoard.model_issues(repo, built("dense"), "selection"))
        end
    end

    # Each node says what a selection may narrow it to: its products, with their columns. A
    # streamliner names even its one product, so another card can ask for it by name.
    @testset "products in the probe" begin
        _fit = Dict(
            "id" => "fit", "card" => Dict(
                "type" => "streamliner",
                "model" => Dict("type" => "dense", "features" => 2),
                "training" => Dict("type" => "batched", "iterations" => 1),
                "funnel" => Dict(
                    "order_by" => [Dict("cols" => "No")],
                    "inputs" => [Dict("cols" => "TEMP")],
                    "targets" => [Dict("cols" => "PRES")]
                ),
            )
        )
        _reader = Dict(
            "id" => "reader", "card" => Dict(
                "type" => "rescale", "method" => Dict("type" => "zscore"), "suffix" => "z",
                "inputs" => [
                    Dict("nodes" => Dict("node" => "fit", "products" => ["prediction"])),
                ],
            )
        )
        params = Dict("nodes" => [_fit, _reader], "groups" => Dict{String, Any}())
        probe = post_probe("train-evaluate-pipeline", params)

        node(id) = only(n for n in probe["result"]["nodes"] if n["id"] == id)
        @test node("fit")["products"] == [Dict("product" => "prediction", "outputs" => ["PRES_hat"])]
        @test node("reader")["inputs"] == ["PRES_hat"]
        @test node("reader")["products"] == []
    end

    @testset "card-ir" begin
        params = JSON.parsefile(joinpath(@__DIR__, "static", "card-ir.json"))
        resp = post("get-card-ir", params)
        payload = resp["result"]
        @test payload["defs"]["col"]["enum"] == ["No", "TEMP"]
        @test payload["defs"]["node"]["enum"] == ["percentile", "tiled"]
        @test payload["defs"]["group"]["enum"] == ["wind"]

        # `cards` is most of the payload and cannot change within a session — `card_ir` takes no
        # vocabulary. A client that has it once asks for `defs` alone afterwards.
        params = Dict("cols" => ["No", "TEMP"], "nodes" => String[], "groups" => String[], "include" => ["defs"])
        resp = post("get-card-ir", params)
        only_defs = resp["result"]
        @test collect(keys(only_defs)) == ["defs"]
        @test only_defs["defs"]["col"]["enum"] == ["No", "TEMP"]

        params = Dict("include" => ["cards"])
        resp = post("get-card-ir", params)
        @test collect(keys(resp["result"])) == ["cards"]

        # `include` written as one string rather than a list of one.
        resp = post("get-card-ir", Dict("include" => "defs"))
        @test collect(keys(resp["result"])) == ["defs"]

        # Anything else is refused in the usual envelope, with a sentence, not with a bare 500.
        resp = post("get-card-ir", Dict("include" => 3))
        @test occursin("include", resp["error"]["data"] |> only_error)
    end

    @testset "pipeline-groups and data download" begin
        # The group dialect: {filters, nodes, groups} with selector-form variable fields, which
        # is what the new UI authors. The flat {filters, cards} shape is gone from this route.
        params = JSON.parsefile(joinpath(@__DIR__, "static", "pipeline-groups.json"))
        @test all(n -> isempty(n["unproduced"]), post_probe("train-evaluate-pipeline", params)["result"]["nodes"])
        resp = post("train-evaluate-pipeline", params)
        @test haskey(resp, "result")
        result = resp["result"]
        summaries = result["summaries"]
        @test summaries[end]["name"] == "_tiled_partition"
        # The run sends its graph, rendered.
        @test startswith(result["graph"], "digraph G{")

        path = joinpath(data_dir, "download.csv")
        resp, bytes = post("get-processed-data", Dict(), path)
        s = String(bytes)
        @test resp["result"] == Dict(
            "Content-Type" => "text/csv", "Content-Length" => string(ncodeunits(s)),
            "Content-Disposition" => "attachment; filename=\"processed-data.csv\"",
        )
        # Every column but the row id, as `export-table` writes the same table.
        l1, l2 = Iterators.take(eachsplit(s, '\n'), 2)
        @test l1 == "No,year,month,day,hour,pm2.5,DEWP,TEMP,PRES,cbwd,Iws,Is,Ir,_percentile_partition,_tiled_partition"
        @test l2 == "8761,2011,1,1,0,NA,-21,-9,1033.0,NW,570.41,0,0,1,1"

        path = joinpath(data_dir, "rows.json")
        params = JSON.parsefile(joinpath(@__DIR__, "static", "fetch.json"))
        resp, bytes = post("fetch-data", params, path)
        headers = resp["result"]
        tbl = JSON.parse(bytes)
        df = DBInterface.execute(DataFrame, DashiBoard.REPOSITORY[], "FROM selection")
        @test tbl["length"] == nrow(df)
        @test [row["No"] for row in tbl["values"]] == df.No[11:60]
        @test headers == Dict(
            "Content-Type" => "application/json",
            "Content-Length" => string(length(bytes))
        )

        # The rows take a different path — DuckDB writes the page as JSON itself, and its writer
        # emits bare `NaN`/`Infinity`, which a browser's JSON.parse rejects.
        # Julia's parser accepts those tokens, so this asserts on the text.
        DBInterface.execute(
            Returns(nothing), DashiBoard.REPOSITORY[],
            """
            CREATE OR REPLACE TABLE selection AS
                SELECT 'inf'::DOUBLE AS invalid, 'NaN'::DOUBLE AS bad, 2.5 AS good, 'x' AS s;
            """
        )
        params = Dict(
            "offset" => 0,
            "limit" => 10,
            "filterModel" => Dict(),
            "sortModel" => [],
            "processed" => true
        )
        resp, bytes = post("fetch-data", params, path)
        tbl = JSON.parse(bytes)
        page = String(bytes)
        @test !occursin("NaN", page) && !occursin("Infinity", page)
        @test isnothing(tbl["values"][1]["invalid"])
        @test isnothing(tbl["values"][1]["bad"])
        @test tbl["values"][1]["good"] == 2.5
        @test tbl["values"][1]["s"] == "x"
    end

    # The working table of a run, written as a file a load can read again: every column
    # but the row id, in the format the extension names.
    @testset "export-table" begin
        ran = post("train-evaluate-pipeline", JSON.parsefile(joinpath(@__DIR__, "static", "pipeline-groups.json")))["result"]
        exported = post("export-table", Dict("path" => "out/selection.parquet"))["result"]
        names = [c["name"] for c in exported["columns"]]
        @test "TEMP" in names
        @test !("_id" in names)
        @test names == [c["name"] for c in ran["summaries"] if c["name"] != "_id"]
        written = DBInterface.execute(DataFrame, repo, "FROM read_parquet('$(joinpath(data_dir, "out", "selection.parquet"))')")
        @test string.(propertynames(written)) == names
        @test haskey(post("export-table", Dict("path" => "../selection.csv")), "error")
        @test haskey(post("export-table", Dict("path" => "selection.xlsx")), "error")
        # A `txt` is read but has no delimiter of its own to be written with.
        txt = only(post("export-table", Dict("path" => "out/selection.txt"))["error"]["data"]["issues"])
        @test (txt["pointer"], txt["reason"]) == ("/path", "format")
        # A `tsv` is written tab-delimited, and loads again.
        @test haskey(post("export-table", Dict("path" => "out/selection.tsv")), "result")
        tsv = joinpath(data_dir, "out", "selection.tsv")
        @test first(eachline(tsv)) == join(names, '\t')
        reloaded = DBInterface.execute(DataFrame, repo, "FROM read_csv('$(tsv)')")
        @test string.(propertynames(reloaded)) == names && nrow(reloaded) == nrow(written)
        # An existing file is kept unless the request says to replace it.
        exists = only(post("export-table", Dict("path" => "out/selection.tsv"))["error"]["data"]["issues"])
        @test (exists["pointer"], exists["reason"]) == ("/path", "exists")
        @test haskey(post("export-table", Dict("path" => "out/selection.tsv", "overwrite" => true)), "result")
        rm(joinpath(data_dir, "out"); recursive = true)
    end

    @testset "validate-card" begin
        # A card checked on its own, which is what a form editing one card actually needs. No
        # document, no graph walk — and `related` gives a pointer per absent name, so the answer
        # lands on the control rather than on the card.
        params = Dict(
            "card" => Dict("type" => "cluster"),
            "cols" => ["No", "TEMP"], "nodes" => String[], "groups" => String[],
            "base" => "/nodes/0/card",
        )
        resp = post("validate-card", params)
        result = resp["result"]
        issue = only(result["issues"])
        @test issue["related"] == ["/nodes/0/card/method", "/nodes/0/card/inputs"]

        # A card with nothing wrong is valid and has no issues.
        params = Dict(
            "card" => Dict(
                "type" => "rescale", "method" => Dict("type" => "zscore"),
                "inputs" => [Dict("cols" => "TEMP")],
            ),
            "cols" => ["No", "TEMP"], "nodes" => String[], "groups" => String[],
        )

        resp = post("validate-card", params)
        @test resp["result"]["valid"]
        @test isempty(resp["result"]["issues"])

        # An unknown card type has no schema to check against, so it answers as a failure rather
        # than throwing out of the handler.
        params = Dict("card" => Dict("type" => "nosuchcard"), "cols" => ["TEMP"])
        resp = post("validate-card", params)
        metadata = resp["error"]["data"]
        @test occursin("not found", only_error(metadata))
        @test metadata["kind"] == "pipeline"
    end

    @testset "probe-bad" begin
        # Probing constructs without executing, so a chain that cannot resolve is a fault the
        # probe reports rather than a crash. `through = ["r", "r"]` asks `r` to carry `TEMP_a`,
        # which it does not read — it reads `TEMP` — so the pipeline refuses to build and the
        # answer names the node responsible.
        params = JSON.parsefile(joinpath(@__DIR__, "static", "probe-bad.json"))
        resp = post_probe("train-evaluate-pipeline", params)
        metadata = resp["error"]["data"]
        @test metadata["kind"] == "pipeline"
        # It arrives in the same shape as a schema failure, so a form reads one list: the card to
        # address, what the chain asked for, and what the offending node would have accepted.
        issue = only(metadata["issues"])
        @test issue["reason"] == "through"
        @test issue["pointer"] == "/nodes/1/card"
        @test issue["found"] == ["TEMP_a"]
        @test issue["allowed"] == ["TEMP"]
        @test issue["products"] == []
        @test occursin("Node `r` does not read TEMP_a", issue["message"])
        # The vocabularies a picker offers from survive the failure, so a form can still correct
        # the chain rather than going blank.
        @test "TEMP" in metadata["cols"]
    end

    @testset "probe-product" begin
        # Each node says how a value may pass through it, one entry per product. A rescale has one,
        # unnamed, so a picker offers the node and nothing to choose within it.
        params = Dict(
            "nodes" => [
                Dict(
                    "id" => "r", "card" => Dict(
                        "type" => "rescale", "method" => Dict("type" => "zscore"),
                        "inputs" => [Dict("cols" => "TEMP")], "suffix" => "a",
                    )
                ),
            ],
            "groups" => Dict{String, Any}(),
        )
        resp = post_probe("train-evaluate-pipeline", params)
        result = resp["result"]
        product = only(only(result["nodes"])["through"])
        @test isnothing(product["product"])
        @test product["cols"] == ["TEMP"]
        @test product["suffix"] == "a"

        @test only(result["nodes"])["lists"] == Dict{String, Any}()
    end

    @testset "variable-transforms" begin
        # A card whose lists a form has to spell out says what they resolved to: here the inputs
        # come from a group and the target through another node.
        fit(funnel) = Dict(
            "nodes" => [
                Dict(
                    "id" => "r", "card" => Dict(
                        "type" => "rescale", "method" => Dict("type" => "zscore"),
                        "inputs" => [Dict("cols" => "PRES")], "suffix" => "z",
                    )
                ),
                Dict(
                    "id" => "fit", "card" => Dict(
                        "type" => "streamliner",
                        "model" => Dict("type" => "dense", "features" => 2),
                        "training" => Dict("type" => "batched", "iterations" => 1),
                        "funnel" => merge(
                            Dict{String, Any}(
                                "order_by" => [Dict("cols" => "No")],
                                "inputs" => [Dict("groups" => "g")],
                                "targets" => [Dict("cols" => "PRES", "through" => ["r"])],
                            ),
                            funnel
                        ),
                    )
                ),
            ],
            "groups" => Dict{String, Any}("g" => [Dict("cols" => ["TEMP", "Iws"])]),
        )
        resp = post_probe("train-evaluate-pipeline", fit(Dict("input_transforms" => Dict("Iws" => "log"))))
        result = resp["result"]
        @test result["nodes"][2]["lists"] == Dict("inputs" => ["TEMP", "Iws"], "targets" => ["PRES_z"])

        # A transform for a column the list does not reach is a pointed issue at its entry.
        resp = post_probe("train-evaluate-pipeline", fit(Dict("input_transforms" => Dict("GONE" => "log"))))
        issue = only(resp["error"]["data"]["issues"])
        @test issue["pointer"] == "/nodes/1/card/funnel/input_transforms/GONE"
    end

    # A reference nothing produces — a formula's free text, which no schema sees — is refused by
    # the probe and by the run alike, before anything runs, with what a form needs to mark it.
    @testset "probe-unproduced" begin
        params = Dict(
            "nodes" => [
                Dict(
                    "id" => "g", "card" => Dict(
                        "type" => "glm", "distribution" => "normal",
                        "formula" => Dict("inputs" => [1, "NOPE"], "target" => Dict("cols" => "TEMP")),
                    )
                ),
            ],
            "groups" => Dict{String, Any}(),
        )
        for call in (post_probe, post)
            data = call("train-evaluate-pipeline", params)["error"]["data"]
            @test data["kind"] == "pipeline"
            issue = only(data["issues"])
            @test issue["reason"] == "unproduced" && issue["pointer"] == "/nodes/0/card"
            @test only(data["nodes"])["unproduced"] == ["NOPE"]
        end
    end

    @testset "probe-group" begin
        # A step naming a product the node does not have is a pointed issue, with what it has.
        params = JSON.parsefile(joinpath(@__DIR__, "static", "probe-groups.json"))
        resp = post_probe("train-evaluate-pipeline", params)
        issue = only(resp["error"]["data"]["issues"])
        @test issue["reason"] == "through"
        @test issue["pointer"] == "/nodes/1/card"
        @test issue["products"] == []
        @test occursin("has no named products", issue["message"])
    end

    @testset "probe-noid" begin
        # A probe reports rather than throws — for *every* way a document can be malformed,
        # not only schema failures. Two nodes with no `id` both resolve to "", which the
        # dependency graph rejects as a duplicate; it must come back as issues, not a 500 that
        # leaves the form with nothing to render and no reason.
        # The run answers the same: the route is public and cannot assume a probe came first.
        params = JSON.parsefile(joinpath(@__DIR__, "static", "probe-noid.json"))
        for call in (post_probe, post)
            metadata = call("train-evaluate-pipeline", params)["error"]["data"]
            @test metadata["kind"] == "pipeline"
            @test occursin("id", only(metadata["errors"]))
        end
    end

    @testset "probe-bad-value" begin
        # A schema failure reaches the client as an issue in the failure's data, addressed by JSON
        # Pointer into the document; what the issue says is Pipelines' to test.
        params = JSON.parsefile(joinpath(@__DIR__, "static", "probe-badvalue.json"))
        resp = post_probe("train-evaluate-pipeline", params)
        metadata = resp["error"]["data"]
        issue = only(metadata["issues"])
        @test issue["pointer"] == "/nodes/0/card/inputs/1/cols"
    end

    @testset "empty-cards" begin
        # A document with no cards. Filter-only is a legitimate run (filter, run, look), and
        # the probe of an empty document is what the UI sends when the last card is removed.
        # Placed before the failing-run block below: this run succeeds and leaves `selection`
        # equal to `source`, which that block's CSV assertion tolerates.
        params = Dict("filters" => [], "nodes" => [], "groups" => Dict{String, Any}())
        resp = post_probe("train-evaluate-pipeline", params)
        @test haskey(resp, "result")
        resp = post("train-evaluate-pipeline", params)
        empty_run = resp["result"]
        @test "TEMP" in [s["name"] for s in empty_run["summaries"]]

        # Groups but no cards: the usual authoring order is groups first, so this is what the UI's
        # continuous probe sends for most of the time a document is being written. It has to
        # resolve — `group_outputs = c.outputs[1:end]` over zero nodes — or the author gets no
        # live finding on their groups until the first card exists.
        groups_only = Dict(
            "filters" => [],
            "nodes" => [],
            "groups" => Dict("g" => [Dict("cols" => "TEMP")]),
        )
        resp = post_probe("train-evaluate-pipeline", groups_only)
        @test haskey(resp, "result")
    end

    @testset "empty-group" begin
        # An empty group is a document the schema accepts (`weather = []` constructs) that
        # resolves to zero columns; a card reading it would die inside the card constructor
        # with an `UndefKeywordError` that names the implementation. The probe and the run both
        # name the group instead.
        reads_empty = Dict(
            "filters" => [],
            "nodes" => [
                Dict(
                    "id" => "z", "card" => Dict(
                        "type" => "rescale", "method" => Dict("type" => "zscore"),
                        "inputs" => [Dict("groups" => "empty")], "suffix" => "z",
                    )
                ),
            ],
            "groups" => Dict("empty" => []),
        )
        for f in (post_probe, post)
            resp = f("train-evaluate-pipeline", reads_empty)
            metadata = resp["error"]["data"]
            @test metadata["kind"] == "pipeline"
            issue = only(metadata["issues"])
            @test issue["pointer"] == "/groups/empty"
            @test issue["reason"] == "empty"
            @test issue["severity"] == "error"
            @test occursin("empty", issue["message"])
            @test !occursin("UndefKeywordError", join(metadata["errors"]))
        end

        # An empty group does not end the reply: a document with an empty group *and* a broken
        # card is told both in one answer, the group first as in the document, so one mistake
        # does not hide the next.
        empty_and_broken = Dict(
            "filters" => [],
            "nodes" => [
                Dict(
                    "id" => "fine", "card" => Dict(
                        "type" => "rescale", "method" => Dict("type" => "zscore"),
                        "inputs" => [Dict("cols" => "TEMP")], "suffix" => "z",
                    )
                ),
                Dict("id" => "broken", "card" => Dict("type" => "rescale")),
            ],
            "groups" => Dict("empty" => []),
        )
        for f in (post_probe, post)
            resp = f("train-evaluate-pipeline", empty_and_broken)
            metadata = resp["error"]["data"]
            @test [(issue["pointer"], issue["reason"]) for issue in metadata["issues"]] ==
                [("/groups/empty", "empty"), ("/nodes/1/card", "required")]
        end

        # Every issue says how bad it is; a schema failure is an error.
        two_broken = Dict(
            "filters" => [],
            "nodes" => [
                Dict("id" => "a", "card" => Dict("type" => "cluster")),
                Dict("id" => "b", "card" => Dict("type" => "split")),
            ],
            "groups" => Dict{String, Any}(),
        )
        resp = post("train-evaluate-pipeline", two_broken)
        metadata = resp["error"]["data"]
        @test all(i["severity"] == "error" for i in metadata["issues"])
    end

    @testset "overwrite" begin
        # Two cards emitting the same column name: the second replaces the first's output (and a
        # source column is replaced the same way — `rescale TEMP suffix = "rescaled"` over a
        # source with `TEMP_rescaled`).
        # A warning, not a rejection: overwriting can be meant.
        same_name = Dict(
            "filters" => [],
            "nodes" => [
                Dict(
                    "id" => "one", "card" => Dict(
                        "type" => "rescale", "method" => Dict("type" => "zscore"),
                        "inputs" => [Dict("cols" => "TEMP")], "suffix" => "z"
                    )
                ),
                Dict(
                    "id" => "two", "card" => Dict(
                        "type" => "rescale", "method" => Dict("type" => "minmax"),
                        "inputs" => [Dict("cols" => "TEMP")], "suffix" => "z"
                    )
                ),
            ],
            "groups" => Dict{String, Any}(),
        )
        resp = post_probe("train-evaluate-pipeline", same_name)
        @test haskey(resp, "result")
        result = resp["result"]
        warning = only(i for i in result["issues"] if i["reason"] == "overwrites")
        @test warning["severity"] == "warning"
        @test warning["pointer"] == "/nodes/1/card"
        @test occursin("TEMP_z", warning["message"])
        resp = post("train-evaluate-pipeline", same_name)
        @test haskey(resp, "result")
    end

    @testset "runtime-error" begin
        # A failed run still rebuilds `selection` from `source` before it dies, so it
        # drops every column the successful pipeline added. Anything asserting on that
        # table — the CSV export above, for instance — has to have run already.
        # A run that the schema accepts and the data defeats: PCA cannot take three components
        # from one column. Nothing static can catch it — the probe accepts the document — so the
        # only place it can be reported is the response to the run itself — an envelope, not a
        # bare 500 with no body, so the client can tell a failed run from one that never happened.
        params = JSON.parsefile(joinpath(@__DIR__, "static", "evaluate-bad.json"))
        resp = post_probe("train-evaluate-pipeline", params)
        @test haskey(resp, "result")
        resp = post("train-evaluate-pipeline", params)
        metadata = resp["error"]["data"]
        # `execution`, not `pipeline`: the document built fine and the *run* is what died. The
        # split is on which call threw, which is observable, rather than on whose fault it is,
        # which is not.
        @test metadata["kind"] == "execution"
        @test !isempty(metadata["errors"])
        # The message is the cause, not the wrapper: the sentence naming the fault, not a
        # `TaskFailedException` with the cause buried two levels inside its stacktrace.
        @test !occursin("TaskFailedException", metadata["errors"][1])
        @test occursin("Binder Error", metadata["errors"][1])
    end

    # A loop is a fault of the document, not of any one card, and Graphs.jl's sentence for it
    # names nothing. The handlers name the members: an issue that points at no item
    # (`pointer = ""`), with the members under `related` and in the message, rather than the bare
    # sentence written on every card that was asked.
    @testset "loops" begin
        rescale(id, input) = Dict(
            "id" => id, "card" => Dict(
                "type" => "rescale", "method" => Dict("type" => "zscore"),
                "inputs" => [input], "suffix" => id,
            )
        )
        looped = Dict(
            "filters" => [],
            "nodes" => [rescale("a", Dict("nodes" => "b")), rescale("b", Dict("nodes" => "a")), rescale("c", Dict("cols" => "TEMP"))],
            "groups" => Dict{String, Any}(),
        )
        for f in (post_probe, post)
            resp = f("train-evaluate-pipeline", looped)
            metadata = resp["error"]["data"]
            @test metadata["kind"] == "pipeline"
            issue = only(metadata["issues"])
            @test issue["reason"] == "loop"
            @test issue["pointer"] == ""
            @test issue["severity"] == "error"
            @test issue["related"] == ["/nodes/0", "/nodes/1"]
            @test issue["message"] == "The input graph contains at least one loop: a, b"
            @test metadata["errors"] == [issue["message"]]
        end

        # Through a group: the group is a member, named and pointed at like one.
        via_group = Dict(
            "filters" => [],
            "nodes" => [rescale("a", Dict("groups" => "g")), rescale("b", Dict("nodes" => "a"))],
            "groups" => Dict("g" => [Dict("nodes" => "b")]),
        )
        issue = only(post_probe("train-evaluate-pipeline", via_group)["error"]["data"]["issues"])
        @test issue["related"] == ["/nodes/0", "/nodes/1", "/groups/g"]
        @test endswith(issue["message"], ": a, b, g")
    end

    # What a card or a group may refer to without making a loop: everything but itself and
    # what depends on it. Sent with the probe so a picker offers only that.
    @testset "referable" begin
        rescale(id, input) = Dict(
            "id" => id, "card" => Dict(
                "type" => "rescale", "method" => Dict("type" => "zscore"),
                "inputs" => [input], "suffix" => id,
            )
        )
        probe(nodes, groups) = post_probe(
            "train-evaluate-pipeline",
            Dict("filters" => [], "nodes" => nodes, "groups" => groups)
        )

        # a ← b ← c, and a group g that reads b
        chain = probe(
            [rescale("a", Dict("cols" => "TEMP")), rescale("b", Dict("nodes" => "a")), rescale("c", Dict("nodes" => "b"))],
            Dict("g" => [Dict("nodes" => "b")]),
        )
        r = chain["result"]["referable"]
        @test r["nodes"][1] == Dict("nodes" => [], "groups" => [])             # everything depends on a
        @test r["nodes"][2] == Dict("nodes" => ["a"], "groups" => [])
        @test r["nodes"][3] == Dict("nodes" => ["a", "b"], "groups" => ["g"])
        @test r["groups"]["g"] == Dict("nodes" => ["a", "b", "c"], "groups" => [])

        # still answered for a document that does not build: a loop
        looped = probe([rescale("a", Dict("nodes" => "b")), rescale("b", Dict("nodes" => "a"))], Dict{String, Any}())
        metadata = looped["error"]["data"]
        @test metadata["referable"]["nodes"] == [Dict("nodes" => [], "groups" => []), Dict("nodes" => [], "groups" => [])]

        # and absent when the graph itself cannot be built
        twins = probe([rescale("a", Dict("cols" => "TEMP")), rescale("a", Dict("cols" => "TEMP"))], Dict{String, Any}())
        @test isnothing(twins["error"]["data"]["referable"])
    end

    # The same calls against handlers built for another layout.
    caller(hs, scope) = (method, params) -> roundtrip(apply_handlers(hs, JSONRequest(; method, params, id = 0); scope))

    # A data directory that does not exist answers an empty listing rather than failing it.
    @testset "a missing data directory" begin
        nowhere, _, _, _scope = DashiBoard.get_handlers(joinpath(data_dir, "does-not-exist"); model_dir, training_dir)
        listed = caller(nowhere, _scope)("list-files", Dict())["result"]
        @test listed["files"] == []
    end

    # One server, for what only a server does: the three endpoints, the GET download, statuses
    # and the CORS headers every reply carries.
    @testset "server" begin
        port = let s = Sockets.listen(Sockets.localhost, 0)
            p = Int(Sockets.getsockname(s)[2]); close(s); p
        end
        url = "http://127.0.0.1:$(port)/"
        server = DashiBoard.launch(data_dir; port, async = true, model_dir, training_dir)
        rpc(endpoint, method, params) = HTTP.post(
            url * endpoint; status_exception = false,
            body = JSON.json((; jsonrpc = "2.0", id = 1, method, params)),
        )

        resp = rpc("rpc", "list-files", Dict())
        # Before parsing: `String(::Vector{UInt8})` empties the buffer it is given.
        @test resp.headers == [
            DashiBoard.CORS_RES_HEADERS...,
            DashiBoard.JSON_HEADERS...,
            "Content-Length" => string(length(resp.body)),
        ]
        @test resp.status == 200 && haskey(JSON.parse(String(resp.body)), "result")

        params = JSON.parsefile(joinpath(@__DIR__, "static", "pipeline-groups.json"))
        @test haskey(JSON.parse(String(rpc("rpc-probe", "train-evaluate-pipeline", params).body))["result"], "nodes")

        resp = rpc("rpc-stream", "fetch-data", Dict("processed" => false, "limit" => 2, "offset" => 0))
        @test resp.status == 200 && length(JSON.parse(String(resp.body))["values"]) == 2
        resp = rpc("rpc-stream", "nope", Dict())
        @test resp.status == 404 && ("Access-Control-Allow-Origin" => "*") in resp.headers
        resp = rpc("rpc-stream", "fetch-data", Dict("processed" => false, "limit" => "x", "offset" => 0))
        @test resp.status == 400 && HTTP.header(resp, "Content-Type") == "application/json"
        @test JSON.parse(String(resp.body))["error"]["code"] == -32602
        failed_run = DashiBase.JSONFailure(; id = 0, error = DashiBase.json_error(DashiBase.internal_error, "boom"))
        @test DashiBoard.stream_status(failed_run) == 500
        notification = JSON.json((; jsonrpc = "2.0", method = "list-files", params = Dict()))
        resp = HTTP.post(url * "rpc"; body = notification, status_exception = false)
        @test resp.status == 204 && isempty(resp.body)

        resp = HTTP.get(url * "get-processed-data"; status_exception = false)
        @test resp.status == 200 && HTTP.header(resp, "Content-Type") == "text/csv"
        @test HTTP.header(resp, "Content-Disposition") == "attachment; filename=\"processed-data.csv\""

        @test ("Access-Control-Allow-Origin" => "*") in HTTP.post(url * "nowhere"; status_exception = false).headers
        @test HTTP.options(url * "rpc").headers == [DashiBoard.CORS_OPTIONS_HEADERS..., "Content-Length" => "0"]
        close(server)
    end

    # With a layout, a file is offered for what its folder says it is, as long as its content
    # agrees; one whose content says otherwise is reported, not offered. It loads a table of its
    # own over the one the testsets above read.
    @testset "files by folder" begin
        mktempdir() do ws
            for d in ("data", "pipeline/sub", "filter")
                mkpath(joinpath(ws, d))
            end
            write(joinpath(ws, "data", "t.csv"), "a,b\n1,2\n")
            write(joinpath(ws, "pipeline", "sub", "p.json"), JSON.json(cards_doc))
            write(joinpath(ws, "filter", "f.json"), JSON.json(Dict("numerical" => Dict(), "categorical" => Dict())))
            laid, _, _, _scope = DashiBoard.get_handlers(
                ws; model_dir, training_dir,
                data_dir = joinpath(ws, "data"), pipeline_dir = joinpath(ws, "pipeline"), filter_dir = joinpath(ws, "filter"),
            )
            lpost = caller(laid, _scope)
            refusal(reply) = only_error(reply["error"]["data"])
            listed = lpost("list-files", Dict())["result"]
            # Grouped by kind, then by path; what is neither table nor document is not mentioned.
            @test [(f["path"], f["kind"]) for f in listed["files"]] == [
                ("sub/p.json", "cards"), ("f.json", "filters"), ("t.csv", "table"),
            ]
            @test listed["folders"] == Dict("table" => "data", "cards" => "pipeline", "filters" => "filter")

            # A path is relative to the kind's own folder, so one path saved as a pipeline and as
            # a filters document lands in twin subfolders.
            filters_doc = Dict("numerical" => Dict(), "categorical" => Dict())
            @test haskey(lpost("write-pipeline", Dict("path" => "sub/mine.json", "document" => cards_doc)), "result")
            @test haskey(lpost("write-filters", Dict("path" => "sub/mine.json", "document" => filters_doc)), "result")
            @test isfile(joinpath(ws, "pipeline", "sub", "mine.json")) && isfile(joinpath(ws, "filter", "sub", "mine.json"))
            @test lpost("read-pipeline", Dict("path" => "sub/mine.json"))["result"]["document"] == cards_doc
            @test lpost("read-filters", Dict("path" => "sub/mine.json"))["result"]["document"] == filters_doc

            # A configuration the same way — here outside the workspace, which a kind route may
            # reach and the general route may not.
            elsewhere = mktempdir()
            model_text = read(joinpath(model_dir, "dense.toml"), String)
            _handlers, _, _, _scope = DashiBoard.get_handlers(ws; model_dir = elsewhere, training_dir)
            apost = caller(_handlers, _scope)
            @test haskey(apost("write-model", Dict("path" => "m.toml", "text" => model_text)), "result")
            @test apost("read-model", Dict("path" => "m.toml"))["result"]["parsed"]["name"] == "basic"
            @test haskey(apost("write-configuration", Dict("path" => joinpath(elsewhere, "n.toml"), "kind" => "model", "text" => model_text)), "error")
            @test haskey(apost("write-training", Dict("path" => "t.toml", "text" => model_text)), "error")

            # A table is loaded from the data folder, not the workspace root.
            loaded = lpost("load-files", Dict("name" => "t", "files" => ["t.csv"]))["result"]["summaries"]
            @test [c["name"] for c in loaded] == ["a", "b", "_id"]
        end
    end

    # What a plugin sees: a store keeping weights between requests, a registry recording each step
    # under the run's id. Last, as it loads tables of its own.
    store, registry = MemoryStore(Dict()), Recorder(0, [], false, 0)
    _handlers, _, _probes, _scope = DashiBoard.get_handlers(ws; data_dir, store, registry)
    spost, sprobe = caller(_handlers, _scope), caller(_probes, _scope)

    write(joinpath(data_dir, "store.csv"), "x\n" * join(1:10, "\n") * "\n")
    upto(n) = Dict(
        "filters" => [Dict("type" => "interval", "colname" => "x", "interval" => Dict("min" => 1, "max" => n))],
        "nodes" => [Dict("id" => "r", "card" => Dict("type" => "rescale", "method" => Dict("type" => "zscore"), "inputs" => [Dict("cols" => "x")]))],
        "groups" => Dict(),
    )
    rescaled() = DBInterface.execute(DataFrame, DashiBoard.REPOSITORY[], "SELECT x, x_rescaled FROM selection ORDER BY x")
    loaded_files = spost("load-files", Dict("files" => ["store.csv"]))
    resp = spost("train-evaluate-pipeline", upto(5))
    after_training = rescaled()

    @testset "a run is recorded under one id" begin
        @test haskey(loaded_files, "result")
        @test resp["result"]["run_id"] == 1
        # One id for the whole run, issued when it ran; a load belongs to no run, and the run is
        # given the record kept on the table it was loaded into.
        @test registry.log == [(:eval, 1)]
        @test RUN_LOADS[1].files == [joinpath(data_dir, "store.csv")]
    end

    # Evaluated on twice the rows with run 1's weights: the first five rescale exactly as they did
    # when trained, which retraining on all ten would not.
    @testset "an evaluation reuses a run's weights" begin
        @test haskey(spost("evaluate-pipeline", merge(upto(10), Dict("from_id" => 1))), "result")
        @test first(rescaled(), 5) == after_training
    end

    @testset "with a registry, an evaluation names from_id" begin
        issue = only(sprobe("evaluate-pipeline", upto(10))["error"]["data"]["issues"])
        @test issue["pointer"] == "/from_id"
        # And names one the registry recorded as trained.
        unknown = only(sprobe("evaluate-pipeline", merge(upto(10), Dict("from_id" => 99)))["error"]["data"]["issues"])
        @test unknown["pointer"] == "/from_id"
        @test unknown["reason"] == "missing"

        # Without a store no weights can be loaded, so none are named; and a run trained without
        # one kept none, so it is recorded as not trained.
        _nostore, _, _nostore_probes, _nostore_scope = DashiBoard.get_handlers(ws; data_dir, registry)
        npost, nprobe = caller(_nostore, _nostore_scope), caller(_nostore_probes, _nostore_scope)
        nostore = only(nprobe("evaluate-pipeline", merge(upto(10), Dict("from_id" => 1)))["error"]["data"]["issues"])
        @test (nostore["pointer"], nostore["reason"]) == ("/from_id", "store")
        unkept = npost("train-evaluate-pipeline", upto(5))["result"]["run_id"]
        @test !RUN_RECORDS[unkept].trained
        @test only(sprobe("evaluate-pipeline", merge(upto(10), Dict("from_id" => unkept)))["error"]["data"]["issues"])["reason"] == "missing"
    end

    # The key reaches the run: its shortfalls are warned about in the probe without stopping the
    # run, the result returns it, and an evaluation on rows keyed otherwise is warned about.
    @testset "the run reports the key" begin
        write(joinpath(data_dir, "ties.csv"), "x\n" * join([1, 1, 2, 3, 4, 5], "\n") * "\n")
        spost("load-files", Dict("files" => ["ties.csv"], "key_columns" => "x"))
        ties = only(sprobe("train-evaluate-pipeline", upto(5))["result"]["issues"])
        @test (ties["pointer"], ties["reason"], ties["found"]) == ("/key_columns", "ties", 1)
        fit = spost("train-evaluate-pipeline", upto(5))["result"]
        @test fit["key_columns"] == ["x"]

        spost("load-files", Dict("files" => ["store.csv"]))
        evaluation = merge(upto(10), Dict("from_id" => fit["run_id"]))
        other = only(sprobe("evaluate-pipeline", evaluation)["result"]["issues"])
        @test (other["pointer"], other["reason"], other["found"]) == ("/from_id", "key_columns", ["x"])
        @test haskey(spost("evaluate-pipeline", evaluation), "result")
        rm(joinpath(data_dir, "ties.csv"))
    end

    # Weights are set by position, so an evaluation runs the trained run's cards: taken from the
    # record when only `from_id` is sent, refused when the cards sent differ, accepted when they
    # differ only in how they are written.
    @testset "an evaluation runs the trained pipeline" begin
        # The probe asks the registry once, for the record everything about `from_id` comes from.
        lookups = registry.lookups
        @test haskey(sprobe("evaluate-pipeline", merge(upto(10), Dict("from_id" => 1))), "result")
        @test registry.lookups == lookups + 1
        @test haskey(spost("evaluate-pipeline", Dict("from_id" => 1)), "result")
        @test first(rescaled(), 5) == after_training

        edited = deepcopy(upto(10))
        edited["nodes"][1]["card"]["suffix"] = "z"
        issue = only(sprobe("evaluate-pipeline", merge(edited, Dict("from_id" => 1)))["error"]["data"]["issues"])
        @test (issue["pointer"], issue["reason"]) == ("/nodes", "trained")

        spelled = deepcopy(upto(10))
        spelled["nodes"][1]["card"]["suffix"] = "rescaled"
        @test haskey(sprobe("evaluate-pipeline", merge(spelled, Dict("from_id" => 1))), "result")
    end

    @testset "get-run" begin
        run = spost("get-run", Dict("run_id" => 1))["result"]
        @test (run["run_id"], run["trained"], run["nodes"]) == (1, true, upto(5)["nodes"])
        @test spost("get-run", Dict("run_id" => 99))["error"]["data"]["kind"] == "run"
    end

    # Where a run's outputs go: a file in the data directory, checked in the probe and written by
    # the store after the run, with the load's key, the columns read and written, and the row id
    # standing in for a missing key.
    @testset "a run writes its outputs" begin
        to(path, extra...) = merge(upto(5), Dict("destination" => Dict("target" => path, extra...)))
        for path in ("../x.csv", "/tmp/x.csv")
            outside = only(sprobe("train-evaluate-pipeline", to(path))["error"]["data"]["issues"])
            @test (outside["pointer"], outside["reason"]) == ("/destination/target", "outside")
        end
        nostore = only(post_probe("train-evaluate-pipeline", to("runs/x.csv"))["error"]["data"]["issues"])
        @test (nostore["pointer"], nostore["reason"]) == ("/destination", "store")

        ran = spost("train-evaluate-pipeline", to("runs/x.csv"))
        @test haskey(ran, "result")
        written = DBInterface.execute(DataFrame, DashiBoard.REPOSITORY[], "FROM read_csv('$(joinpath(data_dir, "runs", "x.csv"))')")
        @test string.(propertynames(written)) == ["x", "x_rescaled", "_id"]
        exists = only(sprobe("train-evaluate-pipeline", to("runs/x.csv"))["error"]["data"]["issues"])
        @test (exists["pointer"], exists["reason"]) == ("/destination/target", "exists")
        @test haskey(sprobe("train-evaluate-pipeline", to("runs/x.csv", "overwrite" => true)), "result")
        # A path under any key but `target` names no destination: the run writes nothing.
        untargeted = merge(upto(5), Dict("destination" => Dict("destination" => "runs/y.csv")))
        @test haskey(spost("train-evaluate-pipeline", untargeted), "result")
        @test !isfile(joinpath(data_dir, "runs", "y.csv"))
        rm(joinpath(data_dir, "runs"); recursive = true)
    end

    # A source only the store reads loads like a file; without a store it is refused.
    @testset "load-source" begin
        loaded = spost("load-source", Dict("source" => Dict("rows" => 3)))["result"]["summaries"]
        @test [c["name"] for c in loaded] == ["x", "_id"]
        record = DashiBoard.read_load_record(DashiBoard.REPOSITORY[], DashiBoard.TableConfig(table = "source", id_var = "_id"))
        @test (record.source, record.files) == (Dict("rows" => 3), String[])
        @test post_probe("load-source", Dict("source" => Dict("rows" => 3)))["error"]["data"]["kind"] == "load"
    end

    # A run that succeeded but could not be recorded is reported as such.
    @testset "a run that cannot be recorded" begin
        # A table loaded without a record, by another tool say.
        spost("load-files", Dict("files" => ["store.csv"]))
        DBInterface.execute(Returns(nothing), DashiBoard.REPOSITORY[], "COMMENT ON TABLE source IS NULL;")
        unrecorded = spost("train-evaluate-pipeline", upto(5))["error"]["data"]
        @test unrecorded["kind"] == "record"
        @test occursin("reload", only(unrecorded["errors"]))

        registry.fail = true
        failed = spost("train-evaluate-pipeline", upto(5))["error"]["data"]
        @test failed["kind"] == "record"
        @test occursin("the registry is down", only(failed["errors"]))
    end
end
