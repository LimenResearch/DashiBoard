module Pipelines

export Card,
    SplitCard,
    WindowFunctionCard,
    RescaleCard,
    ClusterCard,
    DimensionalityReductionCard,
    AnomalyCard,
    GLMCard,
    MixedModelCard,
    InterpCard,
    GaussianEncodingCard,
    StreamlinerCard,
    WildCard

public get_metadata, register_card, CardSpec

public get_model, set_model!, get_state, set_state!

# The two artefacts of one traversal. `card_schema` was already called by
# ExperimentTracking without being declared; `card_ir` and `ir_definitions` are its consumers'
# new entry points. The IR types are deliberately NOT public: an IR serialises through
# `JSON.json` via DashiBase's `show`, so a consumer needs no type name from here.
public card_ir, ir_definitions, card_schema

public register_wild_card, WildCardSettings

public SourceVariables, get_node_inputs, get_node_outputs

public get_source_vars, get_output_vars, unproduced_references, get_id, issue_report, card_issues
# Public for other package users FIXME: resolve without public in other DashiBase modules
public ThroughError, ProductError, through_options, OutputGroup,
    output_spec, OutputSpec, VariableTransformSpec,
    named_products, product_outputs, model_issue,
    products, selected_products, product_groups, select_IR, resolved_lists

public train!, evaljoin, train_evaljoin!

public train, evaluate, inputs, outputs, invertible

public report, visualize, get_card, invert, Node

public default_parser, PARSER, MODEL_DIR, TRAINING_DIR

using Base: Fix1, Fix2, AbstractLock
using Base.ScopedValues: ScopedValue
using Base.MathConstants: γ

using StructUtils: @choosetype, @nonstruct, @defaults, @kwarg, @tags,
    fieldtags, fielddefaults, StructUtils
using JSONSchema: JSONSchema

using JLD2: load_object, save_object

using DashiBase: DashiBase, DashiStyle, join_names, json_schema, @constructible, to_config,
    AbstractMethod, @options, lift_simple_method, lower_simple_method, get_metadata,
    Property, TaggedObjectIR, ObjectIR, OneOrManyIR, EitherIR, ArrayIR, StringIR, NumberIR, IntegerIR, ReferenceIR,
    VARIABLE_DEF, VARIABLES_DEF, NONEMPTY_VARIABLES_DEF,
    StringDict, SymbolDict, Maybe, map_into

using OrderedCollections: OrderedDict, OrderedSet
using Tables: Tables
using DBInterface: DBInterface

using DuckDBUtils: DuckDBUtils,
    Repository,
    get_scratch_file,
    in_schema,
    render_params,
    get_catalog,
    with_table,
    load_table,
    replace_table,
    delete_table,
    with_table_name,
    with_table_names,
    colnames,
    to_nrow,
    to_sql

using FunSQL:
    render,
    SQLNode,
    SQLCatalog,
    Partition,
    Group,
    AggClosure,
    Agg,
    Fun,
    Lit,
    Get,
    Var,
    Select,
    Order,
    Where,
    From,
    LeftJoin,
    Join

using Graphs: SimpleDiGraphFromIterator, DiGraph, Edge,
    inneighbors, outneighbors, nv, add_vertices!, topological_sort

using StatsModels: term, terms, termnames,
    ConstantTerm, Term, InteractionTerm, FormulaTerm, AbstractTerm

using StatsAPI: fit, predict, modelmatrix, RegressionModel,
    aic, bic, coeftable, deviance, loglikelihood, nobs, r2

using StatsBase: fweights, median, sample, mean_and_cov, mean_and_std

using Distributions: Distribution,
    Normal,
    Binomial,
    Gamma,
    InverseGaussian,
    Poisson

using GLM:
    LinearModel,
    GeneralizedLinearModel,
    RegressionModel,
    canonicallink,
    Link,
    CauchitLink,
    CloglogLink,
    IdentityLink,
    InverseLink,
    InverseSquareLink,
    LogitLink,
    LogLink,
    NegativeBinomialLink,
    ProbitLink,
    SqrtLink

using DataInterpolations: ExtrapolationType,
    ConstantInterpolation,
    LinearInterpolation,
    QuadraticInterpolation,
    QuadraticSpline,
    CubicSpline,
    AkimaInterpolation,
    PCHIPInterpolation

using StreamlinerCore:
    AbstractData,
    FunneledData,
    Funnel,
    Model,
    Streaming,
    Training,
    Template,
    Parser,
    default_parser,
    PARSER,
    MODEL_DIR,
    TRAINING_DIR,
    metricname,
    get_rng,
    StreamlinerCore as SC

using Clustering: assignments, kmeans, dbscan, affinityprop, KmeansResult, AffinityPropResult

using Distances: pairwise, SqEuclidean, Euclidean, Cityblock, Chebyshev, Minkowski, HellingerDist, RMSDeviation,
    WeightedSqEuclidean, WeightedEuclidean, WeightedCityblock, WeightedMinkowski, UnionMinkowskiMetric

using LinearAlgebra: diagind, cholesky, Symmetric, LowerTriangular, I, tr

using MultivariateStats: PCA, PPCA, FactorAnalysis, MDS, reconstruct, loadings, principalvars, tvar

using Dates: hour, minute

using URIs: unescapeuri

# Alias to potentially support richer primary keys in the future
const AbstractPrimaryKey = AbstractString
const PrimaryKey = String

include("tables.jl")
include("utils.jl")

include("dict_helpers.jl")
include("card_schema.jl")
include("card.jl")
include("dissimilarities.jl")

include("cards/standard.jl")
include("cards/split.jl")
include("cards/window_function.jl")
include("cards/rescale.jl")
include("cards/cluster.jl")
include("cards/dimensionality_reduction.jl")
include("cards/anomaly.jl")
include("cards/glm.jl")
include("cards/interp.jl")
include("cards/gaussian_encoding.jl")
include("cards/streamliner.jl")
include("cards/wild.jl")

include("node.jl")
include("products.jl")
include("dag.jl")
include("pipeline.jl")

include("group_api/deps.jl")
include("group_api/dag.jl")
include("group_api/schema.jl")

include("serialize.jl")

function __init__()
    register_card("split" => CardSpec(SplitCard, "Split"))
    register_card("window_function" => CardSpec(WindowFunctionCard, "Window Function"))
    register_card("rescale" => CardSpec(RescaleCard, "Rescale"))
    register_card("cluster" => CardSpec(ClusterCard, "Cluster"))
    register_card("dimensionality_reduction" => CardSpec(DimensionalityReductionCard, "Dimensionality Reduction"))
    register_card("anomaly" => CardSpec(AnomalyCard, "Anomaly Detection"))
    register_card("glm" => CardSpec(GLMCard, "GLM"))
    register_card("interp" => CardSpec(InterpCard, "Interpolation"))
    register_card("gaussian_encoding" => CardSpec(GaussianEncodingCard, "Gaussian Encoding"))
    register_card("streamliner" => CardSpec(StreamlinerCard, "Streamliner"))
    return
end

end
