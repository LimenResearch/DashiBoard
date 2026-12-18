using DashiBoard, DataIngestion, Test, Downloads
using DashiBase: apply_handlers, JSONRequest, DashiBase
using JSON: JSON
using HTTP: HTTP
using QueueManager: ChannelJobQueue, QueueManager
using Base.ScopedValues: @with

@testset "resolving workspace" begin
    ws = joinpath(@__DIR__, "static", "workspace")
    r = DashiBoard.read_workspace_file(ws)
    @test r.directories.data == "data"
    @test r.directories.model == "cfg/model"
    @test r.directories.training == "trainings"
    @test r.directories.pipeline == "pipeline"
    @test r.directories.filter == "filter"

    DashiBoard.init_workspace(ws)
    for k in (:data, :model, :training, :pipeline, :filter)
        @test isdir(joinpath("static", "workspace", getproperty(r.directories, k)))
    end

    @test r.server.host == "127.0.0.1"
    @test r.server.port == 9000
    @test r.extensions == Dict("TestExtension" => DashiBoard.ExtensionConfig(is_plugin = true))
end

@testset "launching workspace" begin
    # `Extensions`, `WORKSPACE`, `CONFIG`, `SERVER` are defined in this file
    include("static/workspace/launch.jl")

    try
        handlers, _, scope = DashiBoard.get_handlers(Extensions, WORKSPACE, CONFIG)

        params = Dict("cols" => ["a"], "nodes" => String[], "groups" => String[], "include" => ["cards"])
        req = DashiBase.JSONRequest(; method = "get-card-ir", params, id = 1)
        ir = JSON.parse(JSON.json(DashiBase.apply_handlers(handlers, req; scope)))["result"]
        funnel = only(p for p in ir["cards"]["streamliner"]["properties"] if p["key"] == "funnel")
        transforms = only(p for p in funnel["value"]["objects"][""]["properties"] if p["key"] == "input_transforms")
        @test "double" in transforms["value"]["values"]["enum"]
        # A method the extension defined is what the form describes.
        @test [p["key"] for p in funnel["value"]["objects"]["test"]["properties"]] == ["marker"]

        # test that server is running with extensions
        params = (; cols = ["a"], nodes = String[], groups = String[], include = ["cards"])
        r = HTTP.post("http://127.0.0.1:9000/rpc"; body = JSON.json((; jsonrpc = "2.0", id = 1, method = "get-card-ir", params)))
        funnel = only(p for p in JSON.parse(r.body)["result"]["cards"]["streamliner"]["properties"] if p["key"] == "funnel")
        @test haskey(funnel["value"]["objects"], "test")
    finally
        close(SERVER)
    end
end

mktempdir() do ws
    store_dir = joinpath(ws, "store") |> mkdir
    data_dir = joinpath(ws, "data") |> mkdir
    Downloads.download(
        "https://raw.githubusercontent.com/jbrownlee/Datasets/master/pollution.csv",
        joinpath(data_dir, "pollution.csv")
    )
    config = DashiBoard.WorkspaceConfig()
    repository = DashiBoard.default_repository(ws, config.repository)
    store = DashiBoard.DirectoryStore(store_dir)
    
    DataIngestion.load_files(
        repository,
        [abspath(data_dir, "pollution.csv")],
        "source",
        row_number = DashiBoard.ID_VAR[]
    )

    job_queue = ChannelJobQueue(Channel(Inf), Channel(Inf))

    errormonitor(
        Threads.@spawn DashiBoard.start_rpc_worker(
            job_queue, Main, ws, config; store
        )
    )

    handlers, _, scope = DashiBoard.get_handlers(Main, ws, config; store)
    queued_handlers = DashiBoard.queued_handlers(handlers, job_queue)
    method = "train-evaluate-pipeline"
    params = JSON.parsefile(joinpath(@__DIR__, "static", "pipeline-groups.json"))
    req = JSONRequest(; method, params, id = 0)

    _ = apply_handlers(queued_handlers, req; scope)
    resp = take!(QueueManager.notification_channel(job_queue))
    @test resp isa DashiBase.JSONSuccess
    @test issetequal(readdir(store_dir), ["node_0", "node_1"])

    for i in 1:2
        params["nodes"][i]["from_id"] = params["nodes"][i]["node_id"]
        params["nodes"][i]["node_id"] += 2
    end
    method = "evaluate-pipeline"
    req = JSONRequest(; method, params, id = 0)
    _ = apply_handlers(queued_handlers, req; scope)
    resp = take!(QueueManager.notification_channel(job_queue))
    @test resp isa DashiBase.JSONSuccess
    @test issetequal(readdir(store_dir), ["node_0", "node_1"])

    close(QueueManager.job_channel(job_queue))
end
