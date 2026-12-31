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

diagnostics(_) = NamedTuple()

# Labels below 1 mark the rows in no cluster.
cluster_ids(label) = sort!(unique(Iterators.filter(>(0), label)))

# One column per cluster, in the order of `cluster_ids`. The row weights of the fit are not used.
function cluster_means(X::AbstractMatrix, label::AbstractVector)
    ids = cluster_ids(label)
    position = Dict(id => k for (k, id) in enumerate(ids))
    totals, counts = zeros(size(X, 1), length(ids)), zeros(Int, length(ids))
    for (x, l) in zip(eachcol(X), label)
        l > 0 || continue
        k = position[l]
        counts[k] += 1
        totals[:, k] .+= x
    end
    return totals ./ counts'
end

function _train(cc::ClusterCard, t, id_var::AbstractPrimaryKey)
    X = stack(Fix1(getindex, t), cc.inputs, dims = 1)
    weights = isnothing(cc.weights) ? nothing : t[cc.weights]
    res = cc.method(X; weights)
    label = assignments(res)
    input_means = cluster_means(X, label) # for the report
    return (; label, id = t[id_var], input_means, diagnostics(res)...) # return `label`s and relative `id`s for the evaluation
end

function (cc::ClusterCard)(model, t, id_var::AbstractPrimaryKey)
    # as `predict` is not implemented, we cannot fill in data points outside partition
    # https://github.com/JuliaStats/Clustering.jl/issues/63
    # we simply return those used for the prediction with the correct indices
    return SimpleTable(id_var => model.id, cc.output => model.label)
end

## Report

function report(::Repository, cc::ClusterCard, model)
    (; label) = model
    # a model saved without the means still has its sizes
    input_means = get(model, :input_means, nothing)
    counts = Dict{Int, Int}()
    for l in label
        counts[l] = get(counts, l, 0) + 1
    end
    clusters = map(enumerate(cluster_ids(label))) do (k, id)
        cluster = StringDict("cluster" => id, "rows" => counts[id])
        if !isnothing(input_means)
            cluster["means"] = StringDict(cc.inputs .=> finite_or_nothing.(input_means[:, k]))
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
