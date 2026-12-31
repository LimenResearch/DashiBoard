abstract type ProjectionMethod <: AbstractMethod end

struct PCAMethod <: ProjectionMethod end

(::PCAMethod)(X, n) = fit(PCA, X; maxoutdim = n)

@kwarg struct PPCAMethod <: ProjectionMethod
    iterations::Int = 1000 & (dashi = IntegerIR(minimum = 1),)
    tol::Float64 = 1.0e-6 & (dashi = NumberIR(exclusiveMinimum = 0),)
end

(m::PPCAMethod)(X, n) = fit(PPCA, X; maxoutdim = n, maxiter = m.iterations, m.tol)

@kwarg struct FactorAnalysisMethod <: ProjectionMethod
    iterations::Int = 1000 & (dashi = IntegerIR(minimum = 1),)
    tol::Float64 = 1.0e-6 & (dashi = NumberIR(exclusiveMinimum = 0),)
end

(m::FactorAnalysisMethod)(X, n) = fit(FactorAnalysis, X; maxoutdim = n, maxiter = m.iterations, m.tol)

struct MDSMethod <: ProjectionMethod end

(mds::MDSMethod)(X, n) = fit(MDS, X; maxoutdim = n, distances = false)

const PROJECTION_METHODS = OrderedDict{String, Type}(
    "pca" => PCAMethod,
    "ppca" => PPCAMethod,
    "factoranalysis" => FactorAnalysisMethod,
    "mds" => MDSMethod,
)

@options ProjectionMethod PROJECTION_METHODS

"""
    @kwarg struct DimensionalityReductionCard{M <: ProjectionMethod} <: StandardCard
        method::M
        inputs::Vector{String}
        partition::Union{String, Nothing} = nothing
        n_components::Int
        output::String = "component"
    end

Project `inputs` based on `method`.
Save resulting column as `output`.
"""
@kwarg struct DimensionalityReductionCard{M <: ProjectionMethod} <: StandardCard
    method::M
    inputs::Vector{String} & (dashi = NONEMPTY_VARIABLES_DEF,)
    partition::Maybe{String} = nothing & (dashi = VARIABLE_DEF,)
    n_components::Int & (dashi = IntegerIR(minimum = 1),)
    output::String = "component" & (dashi = StringIR(minLength = 1),)
end

## StandardCard interface

output_vars(drc::DimensionalityReductionCard) = join_names.(drc.output, 1:drc.n_components)

SourceVariables(drc::DimensionalityReductionCard) = SourceVariables(; drc.inputs, drc.partition)

output_spec(drc::DimensionalityReductionCard) =
    [OutputGroup(OutputSpec([drc.output], nothing, drc.n_components))]

function _train(drc::DimensionalityReductionCard, t, ::AbstractPrimaryKey)
    X = stack(Fix1(getindex, t), drc.inputs, dims = 1)
    return drc.method(X, drc.n_components)
end

function (drc::DimensionalityReductionCard)(model, t, id_var::AbstractPrimaryKey)
    X = stack(Fix1(getindex, t), drc.inputs, dims = 1)
    Y = _predict(model, X)
    M, N = size(Y)

    pred_table = SimpleTable(id_var => t[id_var])
    for (i, k) in enumerate(output_vars(drc))
        pred_table[k] = i ≤ M ? Y[i, :] : fill(missing, N)
    end
    return pred_table
end

## Report

function report(::Repository, drc::DimensionalityReductionCard, model)
    training = StringDict("n_components" => size(model, 2))
    merge!(training, projection_report(model, drc.inputs))
    return StringDict("training" => training)
end

# What a projection can say beyond its size: `loadings` has one entry per component for each input.
projection_report(::Any, inputs) = StringDict()

projection_report(model::Union{PPCA, FactorAnalysis}, inputs) =
    StringDict("loadings" => loadings_by_input(model, inputs))

function projection_report(model::PCA, inputs)
    variances = principalvars(model)
    return StringDict(
        "loadings" => loadings_by_input(model, inputs),
        "explained_variance" => finite_or_nothing.(variances),
        "explained_variance_ratio" => finite_or_nothing.(variances ./ tvar(model))
    )
end

loadings_by_input(model, inputs) =
    StringDict(k => finite_or_nothing.(row) for (k, row) in zip(inputs, eachrow(loadings(model))))
