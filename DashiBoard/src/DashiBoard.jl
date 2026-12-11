module DashiBoard

public launch, default_parser

# What a deployment's install and `serve.jl` call.
public init_workspace, provenance, install_deployment, serve_deployment

# What a plugin subtypes and extends, and the scoped values its instances are set in.
public AbstractStore, STORE, save_weights, load_weights!, source_reader, write_outputs
public AbstractRegistry, REGISTRY, issue_run_id, run_record, log_eval, LoadRecord, RunRecord

using Base: Fix1

using Base.ScopedValues: ScopedValue

using HTTP: HTTP, startread, startwrite, closeread

using Logging: Logging, AbstractLogger, with_logger, current_logger

using Scratch: @get_scratch!

using StructUtils: @kwarg, StructUtils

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
using DuckDBUtils: Repository, export_table, to_nrow, colnames, DuckDBUtils

using DataIngestion: data_path, Filter, VariableSummary, DataIngestion

using Pipelines: Pipelines, Parser, default_parser

using StreamlinerCore: StreamlinerCore

# load the PipelinesMakie extension
import AlgebraOfGraphics, CairoMakie

const cache_directory() = @get_scratch!("cache")

const REPOSITORY = Ref{Repository}()

# The column name DashiBoard reserves for its row id, unless the workspace file's `row_id` names
# another: the one place the default is written.
const DEFAULT_ROW_ID = "_id"

const ID_VAR = ScopedValue(DEFAULT_ROW_ID)

# The directory every file route is confined to, and the two kinds of file Pipelines has no
# directory for. The tables' and the configurations' directories are DataIngestion's and
# Pipelines' own scoped values; these complete the set.
const WORKSPACE = ScopedValue(".")
const PIPELINE_DIR = ScopedValue(".")
const FILTER_DIR = ScopedValue(".")

# `options` is the extension's own table, passed as is to its `tracking` (see `get_handlers`).
@kwarg struct ExtensionConfig
    is_plugin::Bool = false
    options::StringDict = StringDict()
end

# The extensions the server was launched with — as the workspace
# file says — and which of them contributed each registry entry
# (`"model:fuzzy"`, `"funnel:time"`, `"transform:y"`).
const EXTENSIONS = ScopedValue(Dict{String, ExtensionConfig}())
const EXTENSION_OF = ScopedValue(Dict{String, String}())

include("store.jl")
include("registry.jl")
include("workspace.jl")
include("interface.jl")
include("key.jl")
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
