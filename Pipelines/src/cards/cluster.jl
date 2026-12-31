"""
    ClusteringMethod <: AbstractMethod

A clustering algorithm and its options, selected in the cluster card's
JSON by `"type"` (see `CLUSTERING_METHODS`). Concrete types are functors
`(m)(X; weights)` fitting the d×N input matrix `X`.
"""
abstract type ClusteringMethod <: AbstractMethod end

"""
    KMeansMethod{D <: DissimilarityMethod} <: ClusteringMethod

k-means (`"type" => "kmeans"`) into a predeclared number of `classes`.
Accepts any [`DissimilarityMethod`](@ref); the default, squared Euclidean,
is the canonical k-means objective — under any other dissimilarity the
center update remains the arithmetic mean (only the true minimizer for
squared Euclidean), so the fit becomes a reasonable heuristic without the
usual convergence guarantee.
"""
@kwarg struct KMeansMethod{D <: DissimilarityMethod} <: ClusteringMethod
    dissimilarity::D = SqEuclideanMethod()
    classes::Int & (dashi = IntegerIR(minimum = 1),)
    iterations::Int = 100 & (dashi = IntegerIR(minimum = 1),)
    tol::Float64 = 1.0e-6 & (dashi = NumberIR(exclusiveMinimum = 0),)
    seed::Maybe{Int} = nothing & (dashi = IntegerIR(minimum = 0),)
end

function (m::KMeansMethod)(X; weights)
    (; classes, iterations, tol, seed) = m
    distance = get_dissimilarity(m.dissimilarity)
    return kmeans(X, classes; maxiter = iterations, tol, rng = get_rng(seed), weights, distance)
end

"""
    DBSCANMethod{D <: MetricMethod} <: ClusteringMethod

DBSCAN (`"type" => "dbscan"`): density-based clusters of points within
`radius` of each other, with the number of clusters coming from the data;
sparse rows are labeled 0 (noise). The dissimilarity is restricted to
[`MetricMethod`](@ref) — the KD-tree behind the fit requires the triangle
inequality — so parsing and the schema only accept true metrics.
"""
@kwarg struct DBSCANMethod{D <: MetricMethod} <: ClusteringMethod
    dissimilarity::D = EuclideanMethod()
    radius::Float64 & (dashi = NumberIR(exclusiveMinimum = 0),)
    min_neighbors::Int = 1 & (dashi = IntegerIR(minimum = 1),)
    min_cluster_size::Int = 1 & (dashi = IntegerIR(minimum = 1),)
end

function (m::DBSCANMethod)(X; weights)
    (; radius, min_neighbors, min_cluster_size) = m
    isnothing(weights) || @warn "Weights not supported in DBSCAN"
    metric = get_dissimilarity(m.dissimilarity)
    return if metric isa UnionMinkowskiMetric
        # with Minkowski metric, the algorithm constructs a KDTree and avoids quadratic cost
        dbscan(X, radius; metric, min_neighbors, min_cluster_size)
    else
        # FIXME: avoid quadratic cost (BallTree or custom tree)
        dbscan(
            pairwise(metric, X, dims = 2), radius;
            metric = nothing, min_neighbors, min_cluster_size,
        )
    end 
end

"""
    AffinityPropagationMethod <: ClusteringMethod

Affinity propagation (`"type" => "affinity_propagation"`): points exchange
messages until a set of exemplars — actual fitted points — emerges, so the
number of clusters comes from the data instead of being predeclared.
`damp`, `maxiter` and `tol` control the message passing. The similarity
matrix is the negative squared Euclidean distance over the card's `inputs`,
built densely: the fit is O(N²) in the training rows. Each point's
self-similarity (its preference; more negative → fewer clusters) is set to
the median of its similarities, the classic default for a moderate number
of clusters.
"""
@kwarg struct AffinityPropagationMethod <: ClusteringMethod
    damp::Float64 = 0.5 & (dashi = NumberIR(minimum = 0, exclusiveMaximum = 1),)
    maxiter::Int = 200 & (dashi = IntegerIR(minimum = 1),)
    tol::Float64 = 1.0e-6 & (dashi = NumberIR(exclusiveMinimum = 0),)
end

function (m::AffinityPropagationMethod)(X; weights)
    (; damp, maxiter, tol) = m
    isnothing(weights) || @warn "Weights not supported in affinity propagation"
    S = -pairwise(SqEuclidean(), X, dims = 2)
    S[diagind(S)] .= vec(median(S, dims = 1))
    res = affinityprop(S; maxiter, tol, damp)
    res.converged ||
        @warn "Affinity propagation did not converge; increase `maxiter` or adjust `damp`"
    return res
end

const CLUSTERING_METHODS = OrderedDict{String, Type}(
    "kmeans" => KMeansMethod,
    "dbscan" => DBSCANMethod,
    "affinity_propagation" => AffinityPropagationMethod,
)

@options ClusteringMethod CLUSTERING_METHODS

# TODO: support custom metrics
"""
    struct ClusterCard{M <: ClusteringMethod} <: StandardCard
        method::M
        inputs::Vector{String}
        weights::Union{String, Nothing} = nothing
        partition::Union{String, Nothing} = nothing
        output::String = "cluster"
    end

Cluster `inputs` based on `method`.
Save resulting column as `output`.
"""
@kwarg struct ClusterCard{M <: ClusteringMethod} <: StandardCard
    method::M
    inputs::Vector{String} & (dashi = NONEMPTY_VARIABLES_DEF,)
    weights::Maybe{String} = nothing & (dashi = VARIABLE_DEF,)
    partition::Maybe{String} = nothing & (dashi = VARIABLE_DEF,)
    output::String = "cluster" & (dashi = StringIR(minLength = 1),)
end

## StandardCard interface

SourceVariables(cc::ClusterCard) = SourceVariables(; cc.inputs, cc.weights, cc.partition)

output_spec(cc::ClusterCard) = [OutputGroup(OutputSpec([cc.output]))]

# What a fit found beyond the labels, kept in the card's model for its report. `centers` has one
# column per cluster, `exemplars` the position among the training rows of each cluster's exemplar.
diagnostics(_) = NamedTuple()
diagnostics(res::KmeansResult) = (; res.centers)
diagnostics(res::AffinityPropResult) = (; res.exemplars)

function _train(cc::ClusterCard, t, id_var::AbstractPrimaryKey)
    X = stack(Fix1(getindex, t), cc.inputs, dims = 1)
    weights = isnothing(cc.weights) ? nothing : t[cc.weights]
    res = cc.method(X; weights)
    label = assignments(res)
    return (; label, id = t[id_var], diagnostics(res)...) # return `label`s and relative `id`s for the evaluation
end

function (cc::ClusterCard)(model, t, id_var::AbstractPrimaryKey)
    # as `predict` is not implemented, we cannot fill in data points outside partition
    # https://github.com/JuliaStats/Clustering.jl/issues/63
    # we simply return those used for the prediction with the correct indices
    return SimpleTable(id_var => model.id, cc.output => model.label)
end

## Report

function report(::Repository, cc::ClusterCard, model)
    (; label, id) = model
    counts = Dict{Int, Int}()
    for l in label
        counts[l] = get(counts, l, 0) + 1
    end
    # labels below 1 mark the rows in no cluster
    clusters = map(sort!(filter(>(0), collect(keys(counts))))) do k
        cluster = StringDict("cluster" => k, "rows" => counts[k])
        if haskey(model, :centers)
            cluster["center"] = StringDict(cc.inputs .=> finite_or_nothing.(model.centers[:, k]))
        end
        if haskey(model, :exemplars)
            cluster["exemplar"] = id[model.exemplars[k]]
        end
        return cluster
    end
    training = StringDict(
        "n_clusters" => length(clusters),
        "noise_rows" => count(<(1), label),
        "clusters" => clusters
    )
    return StringDict("training" => training)
end
