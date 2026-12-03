module DashiBoard

public launch, default_parser

# What a deployment's install and `serve.jl` call.
public init_workspace, provenance, install_deployment, serve_deployment

using Base: Fix1

using Base.ScopedValues: ScopedValue

using HTTP: HTTP, startread, startwrite, closeread

using Logging: Logging, AbstractLogger, with_logger, current_logger

using Scratch: @get_scratch!

using StructUtils: @kwarg

using JSON: JSON

using TOML: TOML

using Graphs: strongly_connected_components, has_edge, gdistances

using DBInterface: DBInterface

using Tables: Tables

using FunSQL:
    SQLNode,
    From,
    Limit,
    Group,
    Select,
    Agg,
    Order,
    Get,
    Asc,
    Desc,
    Fun

using DashiBase: @constructible, to_config, StringDict, Maybe, ProbedThunk, DashiBase
using QueueManager: QueueManager, ChannelJobQueue, queue_job!, start_worker
using DuckDBUtils: Repository, export_table, to_nrow, colnames, DuckDBUtils

using DataIngestion: data_path, Filter, VariableSummary, DataIngestion

using Pipelines: Pipelines, Parser, default_parser

using StreamlinerCore: StreamlinerCore

# load the PipelinesMakie extension
import AlgebraOfGraphics, CairoMakie

const cache_directory() = @get_scratch!("cache")

const REPOSITORY = Ref{Repository}()

# The queue that offloads CPU-heavy work (running a pipeline) from the task that is serving the
# request. One queue, one worker, for the lifetime of the process: a `ChannelJobQueue` for now,
# swappable later for a Redis-backed one without this module noticing. See `run_as_job`.
const JOB_QUEUE = Ref{ChannelJobQueue}()

const ID_VAR = ScopedValue("_id")

# The directory every file route is confined to, and the two kinds of file Pipelines has no
# directory for. The tables' and the configurations' directories are DataIngestion's and
# Pipelines' own scoped values; these complete the set.
const WORKSPACE = ScopedValue(".")
const PIPELINE_DIR = ScopedValue(".")
const FILTER_DIR = ScopedValue(".")

@kwarg struct ExtensionConfig
    is_plugin::Bool = false
end

# The extensions the server was launched with — as the workspace
# file says — and which of them contributed each registry entry
# (`"model:fuzzy"`, `"funnel:time"`, `"transform:y"`).
const EXTENSIONS = ScopedValue(Dict{String, ExtensionConfig}())
const EXTENSION_OF = ScopedValue(Dict{String, String}())

include("workspace.jl")
include("start_worker.jl")
include("interface.jl")
include("handlers.jl")
include("bundle.jl")
include("middleware.jl")
include("launch.jl")

function __init__()
    # DuckDB is single-writer, and the scratchspace path is fixed per package — so every
    # DashiBoard process contends for one file, and the test suite is just another process:
    # running it while a server is up fails at load with "Conflicting lock is held".
    # `DASHIBOARD_CACHE` lets a caller opt out; the default is unchanged.
    cache = get(ENV, "DASHIBOARD_CACHE", cache_directory())
    mkpath(cache)
    REPOSITORY[] = Repository(joinpath(cache, "db.duckdb"))
    return
end

end
