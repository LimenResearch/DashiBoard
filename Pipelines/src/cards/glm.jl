# Formula schema

function formula_IR()
    properties = [
        Property("target" => VARIABLE_DEF, required = true),
        # TODO: make more specific
        Property("inputs" => ArrayIR(), required = true),
    ]
    return ObjectIR(; properties)
end

function mixed_formula_IR()
    properties = [
        Property("target" => VARIABLE_DEF, required = true),
        Property("fixed_effect_terms" => ArrayIR(), required = true),
        Property("random_effect_terms" => ArrayIR(), required = true),
        Property("grouping_factor" => VARIABLE_DEF, required = true),
    ]
    return ObjectIR(; properties)
end

# Lower formula

function israndomeffect end

function flatten_terms(f, filter, ts)
    return Iterators.flatmap(
        Base.broadcastable ∘ f,
        Iterators.filter(filter, Base.broadcastable(ts))
    )
end

get_all_terms(ts) = flatten_terms(identity, Returns(true), ts)

get_fixed_effect_terms(ts) = flatten_terms(identity, !israndomeffect, ts)
get_random_effect_terms(ts) = flatten_terms(t -> t.lhs, israndomeffect, ts)
get_grouping_factors(ts) = flatten_terms(t -> t.rhs, israndomeffect, ts)

function to_term_list(t::AbstractTerm)
    return t isa ConstantTerm ? t.n :
        t isa Term ? termnames(t) :
        t isa InteractionTerm ? termnames(t.terms) :
        throw(ArgumentError("Unsupported term type $(typeof(t))"))
end

# Note: a round-trip will add individual terms in presence
# of an interaction term
# TODO: decide on a correct serialization format
function lower_formula(f::FormulaTerm)::StringDict
    target::String = termnames(f.lhs)
    inputs = to_term_list.(get_all_terms(f.rhs))
    return StringDict("inputs" => inputs, "target" => target)
end

function lower_mixed_formula(f::FormulaTerm)::StringDict
    target::String = termnames(f.lhs)
    fixed_effect_terms = to_term_list.(get_fixed_effect_terms(f.rhs))
    random_effect_terms = to_term_list.(get_random_effect_terms(f.rhs))
    grouping_factors = termnames.(get_grouping_factors(f.rhs))
    isempty(grouping_factors) && throw(ArgumentError("No grouping factor found"))
    allequal(grouping_factors) || throw(ArgumentError("Multiple grouping factor found"))
    grouping_factor = first(grouping_factors)
    return StringDict(
        "fixed_effect_terms" => fixed_effect_terms,
        "random_effect_terms" => random_effect_terms,
        "grouping_factor" => grouping_factor,
        "target" => target,
    )
end

# Lift formula

product_term(x::Union{String, Number}) = term(x)
product_term(x::AbstractVector) = mapfoldl(term, *, x)

composite_term(x::AbstractVector) = mapfoldl(product_term, +, x)

function lift_formula(d::AbstractDict)::FormulaTerm
    inputs::Vector{Any} = d["inputs"]
    target::String = d["target"]
    lhs = term(target)
    rhs = composite_term(inputs)
    return lhs ~ rhs
end

function lift_mixed_formula(d::AbstractDict)::FormulaTerm
    fixed_effect_terms::Vector{Any} = d["fixed_effect_terms"]
    random_effect_terms::Vector{Any} = d["random_effect_terms"]
    grouping_factor::String = d["grouping_factor"]
    target::String = d["target"]
    lhs = term(target)
    rhs = composite_term(fixed_effect_terms) + (composite_term(random_effect_terms) | term(grouping_factor))
    return lhs ~ rhs
end

StructUtils.structlike(::DashiStyle, ::Type{<:FormulaTerm}) = false

# Distribution

const NOISE_MODELS = OrderedDict(
    "normal" => Normal(),
    "binomial" => Binomial(),
    "gamma" => Gamma(),
    "inversegaussian" => InverseGaussian(),
    "poisson" => Poisson(),
)

function StructUtils.lift(::DashiStyle, ::Type{Distribution}, k::AbstractString)
    return NOISE_MODELS[k], nothing
end

StructUtils.lower(::DashiStyle, d::Distribution) = findfirst(==(d), NOISE_MODELS)

# Link

const LINK_TYPES = OrderedDict(
    "cauchit" => CauchitLink,
    "cloglog" => CloglogLink,
    "identity" => IdentityLink,
    "inverse" => InverseLink,
    "inversesquare" => InverseSquareLink,
    "logit" => LogitLink,
    "log" => LogLink,
    "negativebinomial" => NegativeBinomialLink,
    "probit" => ProbitLink,
    "sqrt" => SqrtLink,
)

function StructUtils.lift(::DashiStyle, ::Type{Link}, k::AbstractString)
    return LINK_TYPES[k](), nothing
end

function StructUtils.lower(::DashiStyle, l::Link)
    return findfirst(Fix1(isa, l), LINK_TYPES)
end

# GLM cards

abstract type AbstractGLMCard <: StandardCard end

function has_grouping_factor end

is_linear_model(distribution::Distribution, link::Link) = isa(distribution, Normal) && isa(link, IdentityLink)

_fit(args...; weights) = isnothing(weights) ? fit(args...) : fit(args...; weights)

function train_glm(gc::AbstractGLMCard, t, LinearModelType, GeneralizedLinearModelType; weights)
    (; formula, distribution, link) = gc
    # TODO save slim version of model with no data
    return if is_linear_model(distribution, link)
        _fit(LinearModelType, formula, t; weights)
    else
        _fit(GeneralizedLinearModelType, formula, t, distribution, link; weights)
    end
end

## StandardCard interface

isterm(x::AbstractTerm) = x isa Term
target_var(gc::AbstractGLMCard) = termnames(gc.formula.lhs)
output_var(gc::AbstractGLMCard) = join_names(target_var(gc), gc.suffix)

function SourceVariables(gc::AbstractGLMCard)
    input_terms = union(flatten_terms(terms, Returns(true), gc.formula.rhs))
    return SourceVariables(;
        inputs = termnames.(filter(isterm, input_terms)),
        targets = [target_var(gc)],
        gc.weights, gc.partition
    )
end

output_spec(gc::AbstractGLMCard) = [OutputGroup(VariableTransformSpec([target_var(gc)], gc.suffix))]

## GLMCard

"""
    struct GLMCard{D <: Distribution, L <: Link} <: Card
        distribution::D = Normal()
        link::L = canonicallink(distribution)
        formula::FormulaTerm
        weights::Union{String, Nothing} = nothing
        partition::Union{String, Nothing} = nothing
        suffix::String = "hat"
    end

Run a Generalized Linear Model (GLM) based on `formula`.
"""
@kwarg struct GLMCard{D <: Distribution, L <: Link} <: AbstractGLMCard
    distribution::D = Normal() & (dashi = StringIR(enum = collect(keys(NOISE_MODELS))),)
    link::L = canonicallink(distribution) & (
        dashi = StringIR(enum = collect(keys(LINK_TYPES)), default = nothing),
    )
    formula::FormulaTerm & (
        dashi = formula_IR(),
        lift = lift_formula,
        lower = lower_formula,
    )
    weights::Maybe{String} = nothing & (dashi = VARIABLE_DEF,)
    partition::Maybe{String} = nothing & (dashi = VARIABLE_DEF,)
    suffix::String = "hat" & (dashi = StringIR(minLength = 1),)
end

has_grouping_factor(::Type{GLMCard}) = false

function _train(gc::GLMCard, t, ::AbstractPrimaryKey)
    weights = isnothing(gc.weights) ? nothing : fweights(t[gc.weights])
    return train_glm(gc, t, LinearModel, GeneralizedLinearModel; weights)
end

function (gc::GLMCard)(model, t, id_var::AbstractPrimaryKey)
    return SimpleTable(id_var => t[id_var], output_var(gc) => predict(model, t))
end

## MixedModelCard

"""
    struct MixedModelCard{D <: Distribution, L <: Link} <: Card
        distribution::D = Normal()
        link::L = canonicallink(distribution)
        formula::FormulaTerm
        weights::Union{String, Nothing} = nothing
        partition::Union{String, Nothing} = nothing
        suffix::String = "hat"
    end

Run a Mixed Model based on `formula`.
To use this card, you must load the MixedModels.jl package first.
"""
@kwarg struct MixedModelCard{D <: Distribution, L <: Link} <: AbstractGLMCard
    distribution::D = Normal() & (dashi = StringIR(enum = collect(keys(NOISE_MODELS))),)
    link::L = canonicallink(distribution) & (
        dashi = StringIR(enum = collect(keys(LINK_TYPES)), default = nothing),
    )
    formula::FormulaTerm & (
        dashi = mixed_formula_IR(),
        lift = lift_mixed_formula,
        lower = lower_mixed_formula,
    )
    weights::Maybe{String} = nothing & (dashi = VARIABLE_DEF,)
    partition::Maybe{String} = nothing & (dashi = VARIABLE_DEF,)
    suffix::String = "hat" & (dashi = StringIR(minLength = 1),)
end

has_grouping_factor(::Type{MixedModelCard}) = true

function (gc::MixedModelCard)(model, t, id_var::AbstractPrimaryKey)
    M = modelmatrix(model)
    col = first(eachcol(M))
    # this column is required, see https://github.com/JuliaStats/MixedModels.jl/issues/626
    t[target_var(gc)] = zero(col)
    # TODO: understand what to do with new values of grouping variable (in particular, `predict` vs `simulate`)
    return SimpleTable(id_var => t[id_var], output_var(gc) => predict(model, t))
end

## Report

function fit_report(model)
    table = coeftable(model)
    estimates, errors, pvalues = table.cols[1], table.cols[2], table.cols[table.pvalcol]
    coefficients = map(table.rownms, estimates, errors, pvalues) do name, estimate, error, pvalue
        StringDict(
            "name" => name,
            "estimate" => finite_or_nothing(estimate),
            "std_error" => finite_or_nothing(error),
            "p_value" => finite_or_nothing(pvalue)
        )
    end
    return StringDict(
        "coefficients" => coefficients,
        "nobs" => finite_or_nothing(nobs(model)),
        "deviance" => finite_or_nothing(deviance(model)),
        "loglikelihood" => finite_or_nothing(loglikelihood(model)),
        "aic" => finite_or_nothing(aic(model)),
        "bic" => finite_or_nothing(bic(model))
    )
end

function report(::Repository, gc::GLMCard, model)
    training = fit_report(model)
    if is_linear_model(gc.distribution, gc.link)
        training["r2"] = finite_or_nothing(r2(model))
    end
    return StringDict("training" => training)
end
