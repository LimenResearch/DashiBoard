using Pipelines: Node, invert, get_card, get_model, set_model!, get_state, set_state!
using Pipelines, DataIngestion, DuckDBUtils, StreamlinerCore
using Graphs: topological_sort, nv, edges
using DBInterface, DataFrames, Graphs, JSON, Downloads
using JSONSchema: JSONSchema
using StatsBase: fweights, denserank
using Clustering, GLM, MixedModels, DataInterpolations, Distributions, Dates, Statistics
using MultivariateStats: PCA, PPCA, FactorAnalysis, MDS, loadings, principalvars
using FunSQL: Get, Select, Partition, From, Order
using TOML: TOML
using Accessors: @set
using Base.ScopedValues: @with
using Test

include("twofold.jl")
include("groups.jl")
include("evaluation.jl")
include("schemas.jl")
include("cards.jl")
include("products.jl")
include("stateful.jl")
include("parametric_cards.jl")
include("metadata.jl")
include("utils.jl")
