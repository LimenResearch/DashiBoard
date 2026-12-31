module PipelinesMixedModelsExt

using Pipelines:
    AbstractPrimaryKey, train_glm, fit_report, finite_or_nothing,
    MixedModelCard, CardSpec,
    register_card, Repository, StringDict, Pipelines
using MixedModels: LinearMixedModel, GeneralizedLinearMixedModel, RandomEffectsTerm, nlevs, varest

Pipelines.israndomeffect(t) = t isa RandomEffectsTerm

function Pipelines._train(gc::MixedModelCard, t, ::AbstractPrimaryKey)
    weights = isnothing(gc.weights) ? nothing : t[gc.weights]
    return train_glm(gc, t, LinearMixedModel, GeneralizedLinearMixedModel; weights)
end

function Pipelines.report(::Repository, ::MixedModelCard, model)
    training = fit_report(model)
    training["n_groups"] = nlevs(only(model.reterms))
    training["random_effects"] = [
        StringDict("name" => string(name), "variance" => finite_or_nothing(abs2(σ)))
            for (name, σ) in pairs(only(model.σs))
    ]
    if model isa LinearMixedModel
        training["residual_variance"] = finite_or_nothing(varest(model))
    end
    return StringDict("training" => training)
end

function __init__()
    return register_card("mixed_model" => CardSpec(MixedModelCard, "Mixed Model"))
end

end
