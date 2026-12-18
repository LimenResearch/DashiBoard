module DashiBoard

public launch, default_parser

# What a deployment's install and `serve.jl` call.
public init_workspace, provenance, install_deployment, serve_deployment

using Base: Fix1, Fix2

using Base.ScopedValues: ScopedValue

using HTTP: HTTP, startread, startwrite, closeread

using Logging: Logging, AbstractLogger, with_logger, current_logger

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

using DashiBase: @constructible, to_config, map_into, StringDict, Maybe, ProbedThunk, DashiBase
using QueueManager: QueueManager, AbstractJobQueue, queue_job!, start_worker
using DuckDBUtils: Repository, export_table, to_nrow, colnames, DuckDBUtils

using DataIngestion: data_path, Filter, VariableSummary, DataIngestion

using Pipelines: Pipelines, Parser, default_parser, Node

using StreamlinerCore: StreamlinerCore

# load the PipelinesMakie extension
import AlgebraOfGraphics, CairoMakie

const REPOSITORY = ScopedValue{Repository}()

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

include("registry.jl")
include("store.jl")
include("workspace.jl")
include("start_worker.jl")
include("interface.jl")
include("handlers.jl")
include("bundle.jl")
include("middleware.jl")
include("launch.jl")

end
