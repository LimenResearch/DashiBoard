# Pipelines

```@meta
CurrentModule = Pipelines
```

Pipelines is a library designed to generate and evaluate data analysis pipelines.

## Transformation interface

```@docs
Pipelines.Card
Pipelines.Card(::AbstractDict)
Pipelines.Card(::AbstractDict, ::AbstractDict)
Pipelines.train
Pipelines.evaluate
Pipelines.get_node_inputs
Pipelines.get_node_outputs
Pipelines.invertible
```

## What a card writes

A card says what it writes with `output_spec`: a list of groups, each named when the card writes
more than one thing. A group that derives its columns from those the card was given
(`VariableTransformSpec`) is one a `through` chain can pass a value through; one that writes names
of its own (`OutputSpec`) is not.

```@docs
Pipelines.output_spec
Pipelines.OutputGroup
Pipelines.OutputSpec
Pipelines.VariableTransformSpec
Pipelines.products
Pipelines.selected_products
Pipelines.product_groups
```

## Pipeline computation

```@docs
Pipelines.Node
Pipelines.train!
Pipelines.evaljoin
Pipelines.train_evaljoin!
```

## Pipeline reports

A run answers with one report per card, in the order of the cards:

```json
{"id": "my_glm", "type": "glm", "training": {"r2": 0.8}, "evaluation": {}, "error": {}}
```

`training` is what the card learned, and `evaluation` is what it wrote in this run. When a pipeline
is evaluated without training, `training` still describes the original fit. `error` is
`{"message": ...}` when the report could not be computed. A number that is not defined is `null`.

| Card | Section | Keys |
|---|---|---|
| `split` | `evaluation` | `training_rows`, `validation_rows` |
| `rescale` | `training` | `method`; `statistics`: a list of `column`, `group` and the statistics of the method (none for `log` and `logistic`) |
| `cluster` | `training` | `n_clusters`, `noise_rows`; `clusters`: a list of `cluster` and `rows`, with `center` by input (`kmeans` only) or `exemplar`, the primary key of a training row (`affinity_propagation` only) |
| `dimensionality_reduction` | `training` | `n_components`; `loadings` by input, one per component (not for `mds`); `explained_variance` and `explained_variance_ratio` (`pca` only) |
| `anomaly` | `evaluation` | `rows`, `min`, `max`, `mean`; `quantiles`: `0.5`, `0.9`, `0.95`, `0.99` |
| `glm` | `training` | `coefficients`: a list of `name`, `estimate`, `std_error` and `p_value`; `nobs` (the total weight, if weighted), `deviance`, `loglikelihood`, `aic`, `bic`; `r2` (normal distribution with identity link only) |
| `mixed_model` | `training` | as `glm` without `r2`; `n_groups`; `random_effects`: a list of `name` and `variance`; `residual_variance` (normal distribution with identity link only) |
| `streamliner` | `training` | the loss and each metric on the training rows; the same on the validation rows under a further key, `validation` |

The other cards have nothing to report.

```@docs
Pipelines.report
```

## Pipeline visualizations

```@docs
Pipelines.visualize
```

## Cards

```@docs
Pipelines.SplitCard
Pipelines.WindowFunctionCard
Pipelines.RescaleCard
Pipelines.ClusterCard
Pipelines.DimensionalityReductionCard
Pipelines.AnomalyCard
Pipelines.GLMCard
Pipelines.MixedModelCard
Pipelines.InterpCard
Pipelines.GaussianEncodingCard
Pipelines.StreamlinerCard
Pipelines.WildCard
```

## Card registration

```@docs
Pipelines.register_card
Pipelines.CardSpec
```
