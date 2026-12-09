function get_handlers(
        workspace::AbstractString;
        data_dir::AbstractString = mkpath(abspath(workspace, "data")),
        pipeline_dir::AbstractString = mkpath(abspath(workspace, "pipeline")),
        filter_dir::AbstractString = mkpath(abspath(workspace, "filter")),
        model_dir::AbstractString = mkpath(abspath(workspace, "model")),
        training_dir::AbstractString = mkpath(abspath(workspace, "training")),
        parser::Pipelines.Parser = Pipelines.default_parser(),
        extensions::AbstractDict = Dict{String, ExtensionConfig}(),
        extension_of::AbstractDict = Dict{String, String}(),
        store::Maybe{AbstractStore} = nothing,
        registry::Maybe{AbstractRegistry} = nothing,
        callbacks::NamedTuple = (;)
    )

    # A misspelt event would otherwise be a list nothing ever calls.
    unknown = setdiff(keys(callbacks), (:load, :select, :train, :eval))
    isempty(unknown) || throw(ArgumentError("no event named $(join(unknown, ", ")) for callbacks"))

    handlers, stream_handlers = StringDict(), StringDict()

    handlers["list-files"] = list_files
    handlers["read-document"] = StructuredHandler(read_document, :document)
    handlers["write-document"] = StructuredHandler(write_document, :document)
    handlers["list-configurations"] = list_configurations
    handlers["read-configuration"] = StructuredHandler(read_configuration, :configuration)
    handlers["write-configuration"] = StructuredHandler(write_configuration, :configuration)

    for (name, kind, content, shape) in KIND_ROUTES
        reader, writer = shape === :document ? (read_document, write_document) : (read_configuration, write_configuration)
        handlers["read-$(name)"] = KindHandler(reader, kind, content)
        handlers["write-$(name)"] = KindHandler(writer, kind, content)
    end

    handlers["load-files"] = StructuredHandler(load_files, :load)
    handlers["load-source"] = StructuredHandler(load_source, :load)
    handlers["get-card-ir"] = get_card_ir
    handlers["validate-card"] = StructuredHandler(validate_card, :pipeline)
    handlers["evaluate-pipeline"] = evaluate_pipeline
    handlers["train-evaluate-pipeline"] = train_evaluate_pipeline

    stream_handlers["bundle-pipeline"] = StructuredHandler(bundle_pipeline, :bundle)
    stream_handlers["fetch-data"] = fetch_data
    stream_handlers["get-processed-data"] = get_processed_data

    scope = (
        Pipelines.PARSER => parser,
        Pipelines.MODEL_DIR => model_dir,
        Pipelines.TRAINING_DIR => training_dir,
        DataIngestion.DATA_DIR => data_dir,
        WORKSPACE => workspace,
        PIPELINE_DIR => pipeline_dir,
        FILTER_DIR => filter_dir,
        EXTENSIONS => extensions,
        EXTENSION_OF => extension_of,
        STORE => store,
        REGISTRY => registry,
        # `callbacks` names lists by event: `(; train = [f, g])`; an event not named has none.
        LOAD_CALLBACK => collect(Any, get(callbacks, :load, ())),
        SELECT_CALLBACK => collect(Any, get(callbacks, :select, ())),
        TRAIN_CALLBACK => collect(Any, get(callbacks, :train, ())),
        EVAL_CALLBACK => collect(Any, get(callbacks, :eval, ())),
    )

    return handlers, stream_handlers, DashiBase.probe_handlers(handlers), scope
end

function launch(
        handlers::AbstractDict,
        stream_handlers::AbstractDict,
        probe_handlers::AbstractDict;
        scope = (),
        host::AbstractString = "127.0.0.1",
        port::Integer = 8080,
        async::Bool = false
    )

    router = HTTP.Router(
        HTTP.streamhandler(cors404),
        HTTP.streamhandler(cors405)
    )

    scope_dict = Dict{ScopedValue, Any}(scope)
    HTTP.register!(router, "POST", "/rpc", JSONHandler(handlers, scope_dict))
    HTTP.register!(router, "POST", "/rpc-probe", JSONHandler(probe_handlers, scope_dict))
    stream_handler = JSONStreamHandler(stream_handlers, scope_dict)
    HTTP.register!(router, "POST", "/rpc-stream", stream_handler)
    # The table download as a plain GET: a link cannot carry a JSON-RPC body, and only a download
    # the browser makes itself streams to disk rather than through the page's memory.
    HTTP.register!(router, "GET", "/get-processed-data", stream -> stream_response(stream_handler, stream, PROCESSED_DATA_REQUEST))

    cors_router = router |> CorsMiddleware

    # The server's tasks inherit the logger, so everything they log is flushed too.
    return with_logger(FlushingLogger(current_logger())) do
        server = HTTP.listen!(cors_router, host, port)
        # # Said once the port is bound, so whoever waits for it can connect straight away.
        @info "DashiBoard is listening" url = "http://$(host):$(port)" environment = Base.active_project()
        async ? server : wait(server)
    end
end

"""
    launch(workspace; host, port, async, data_dir, pipeline_dir, filter_dir, model_dir, training_dir, parser, store, registry, callbacks)

Serve DashiBoard for `workspace`, the directory every file route is confined to.

Five directories say where each kind of file is: `data_dir` the tables, `pipeline_dir` and
`filter_dir` the documents, `model_dir` and `training_dir` the configurations. Each defaults to
the workspace itself, which is a flat folder with everything in it; `serve_deployment` is where a
deployment's layout and `dashiboard.toml` turn into these keywords. `extensions` and
`extension_of` are the extensions loaded and what each registered, for a download to name them.
`store` and `registry` are a plugin's `AbstractStore` and `AbstractRegistry`; without them, runs
keep nothing beyond the request and record nothing. `callbacks` names, by event (`load`,
`select`, `train`, `eval`), the functions that follow a run as it happens.
"""
function launch(
        workspace::AbstractString;
        host::AbstractString = "127.0.0.1",
        port::Integer = 8080,
        async::Bool = false,
        data_dir::AbstractString = workspace,
        pipeline_dir::AbstractString = workspace,
        filter_dir::AbstractString = workspace,
        model_dir::AbstractString = workspace,
        training_dir::AbstractString = workspace,
        parser::Pipelines.Parser = Pipelines.default_parser(),
        extensions::AbstractDict = Dict{String, ExtensionConfig}(),
        extension_of::AbstractDict = Dict{String, String}(),
        store::Maybe{AbstractStore} = nothing,
        registry::Maybe{AbstractRegistry} = nothing,
        callbacks::NamedTuple = (;)
    )

    handlers, stream_handlers, probe_handlers, scope = get_handlers(
        workspace;
        data_dir, pipeline_dir, filter_dir, model_dir, training_dir,
        parser, extensions, extension_of, store, registry, callbacks,
    )

    return launch(handlers, stream_handlers, probe_handlers; scope, host, port, async)
end

"""
    FlushingLogger(logger)

`logger`, with standard error flushed after every record. Julia block-buffers `stderr` when it is
a file — a redirected log, a batch job's output — so without this nothing the server says reaches
the file while it runs, not even that it is listening.
"""
struct FlushingLogger{L <: AbstractLogger} <: AbstractLogger
    logger::L
end

Logging.min_enabled_level(l::FlushingLogger) = Logging.min_enabled_level(l.logger)
Logging.shouldlog(l::FlushingLogger, args...) = Logging.shouldlog(l.logger, args...)
Logging.catch_exceptions(l::FlushingLogger) = Logging.catch_exceptions(l.logger)

function Logging.handle_message(l::FlushingLogger, args...; kwargs...)
    Logging.handle_message(l.logger, args...; kwargs...)
    flush(stderr)
    return
end
