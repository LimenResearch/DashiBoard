## Card interface

"""
    abstract type Card end

Abstract supertype to encompass all possible cards.

Current implementations:

- [`SplitCard`](@ref) (`type = "split"`),
- [`WindowFunctionCard`](@ref) (`type = "window_function"`),
- [`RescaleCard`](@ref) (`type = "rescale"`),
- [`ClusterCard`](@ref) (`type = "cluster"`),
- [`DimensionalityReductionCard`](@ref) (`type = "dimensionality_reduction"`),
- [`AnomalyCard`](@ref) (`type = "anomaly"`),
- [`GLMCard`](@ref) (`type = "glm"`),
- [`MixedModelCard`](@ref) (`type = "mixed_model"`),
- [`InterpCard`](@ref) (`type = "interp"`),
- [`GaussianEncodingCard`](@ref) (`type = "gaussian_encoding"`),
- [`StreamlinerCard`](@ref) (`type = "streamliner"`),
- [`WildCard`](@ref).
"""
abstract type Card end

abstract type StandardCard <: Card end
abstract type SQLCard <: Card end
abstract type StreamingCard <: Card end

function choose_card(d::AbstractDict)
    type::String = d["type"]
    return CARD_SPECS[type].type
end

@choosetype DashiStyle Card choose_card

"""
    Card(d::AbstractDict)

Generate a [`Card`](@ref) based on a configuration dictionary `d`.

## Examples

Dictionaries are given in TOML format for clarity.

Card configuration `d`:

```toml
type = "cluster"
method = "kmeans"
method_options = {classes = 3}
inputs = [
    "wind_10m",
    "wind_20m",
    "temperature_10m",
    "temperature_20m",
    "precipitation",
    "irradiance",
    "humidity"
]
```

Resulting card:

```julia-repl
julia> card = Card(d);

julia> typeof(card)
ClusterCard

julia> card.clusterer
Pipelines.KMeansMethod(3, 100, 1.0e-6, nothing)

julia> card.inputs
7-element Vector{String}:
 "wind_10m"
 "wind_20m"
 "temperature_10m"
 "temperature_20m"
 "precipitation"
 "irradiance"
 "humidity"
```
"""
@constructible Card

"""
    Card(d::AbstractDict, params::AbstractDict; recursive::Integer = 1)

Generate a [`Card`](@ref) based on a _parametric_ configuration dictionary `d`
and parameter dictionary `params`.
The value `recursive` denotes how many times to process replaced variables.
Use `recursive = 0` to avoid recursion altogether and a large number to allow
arbitrary recursion.

!!! warning
    Parametric configurations are experimental, the API is not yet
    fully stabilized and documented.

## Current implementation

- Variable substitution based on key `-v`
- Splicing variable substitution based on key `-s`
- Range substitution based on key `-r`
- Splicing joining with underscore based on key `-j`

## Examples

Dictionaries are given in TOML format for clarity.

Initial card configuration `d`:

```toml
type = "cluster"
method = "kmeans"
method_options = {classes = {"-v" = "nclasses"}}
inputs = [
    {"-j" = ["component", {"-r" = 3}]},
    {"-j" = [["wind", "temperature"], ["10m", "20m"]]},
    {"-s" = "additional_input_vars"},
    "humidity"
]
```

Parameter dictionary `params`:

```toml
nclasses = 3
additional_input_vars = ["precipitation", "irradiance"]
```

Final card configuration `Pipelines.apply_helpers(d, params; recursive)`:

```toml
method = "kmeans"
classes = 3
type = "cluster"
inputs = [
    "component_1",
    "component_2",
    "component_3",
    "wind_10m",
    "wind_20m",
    "temperature_10m",
    "temperature_20m",
    "precipitation",
    "irradiance",
    "humidity"
]
```
"""
function Card(d::AbstractDict, params::AbstractDict; recursive::Integer = 1)
    return Card(apply_helpers(d, params; recursive))
end

## Encode how a given card uses table variables

@kwarg struct SourceVariables
    order_by::Vector{String} = String[]
    group_by::Vector{String} = String[]
    helpers::Vector{String} = String[]
    inputs::Vector{String} = String[]
    inverse_inputs::Vector{String} = String[]
    targets::Vector{String} = String[]
    weights::Maybe{String} = nothing
    partition::Maybe{String} = nothing
end

## Training and evaluation

"""
    invertible(c::Card)::Bool

Return `true` for invertible cards, `false` otherwise.
"""
invertible(::Card) = false

"""
    train(
        repository::Repository, card::Card, source;
        schema::Union{AbstractString, Nothing} = nothing
    )

Return a trained model for a given `card` on a table `table` in the database `repository.db`.
"""
function train end

"""
    evaluate(
        repository::Repository,
        card::Card,
        model,
        (source, destination)::Pair,
        id_var::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing,
        invert::Bool = false
    )

Replace table `destination` in the database `repository.db` with the outcome of executing the `card`
on the table `source`.
The column `id_var` should be a primarye key of the `source` table.
The new table `destination` will then also have an additional column `id_var`,
to be joined with the column `id_var` of the original table.

A valid implementation of `evaluate` must return the list of output variables added to `destination`.

Here, `model` represents the result of `train(repository, card, source; schema)`.
See also [`train`](@ref).

    evaluate(
        repository::Repository,
        card::Card,
        model,
        state,
        (source, destination)::Pair,
        id_var::AbstractString;
        kwargs...
    )

Evaluate as above, given the `state` left by the previous evaluation (`nothing` before the first),
and return the output variables together with the state for the next one.

A node always evaluates its card through this method. By default, it ignores `state`, calls the
method above, and returns `state` unchanged, so only a card whose evaluation depends on earlier
ones overloads it. The overload must type `repository::Repository`, as here, or it is ambiguous
with the default.
"""
function evaluate end

function evaluate(
        repository::Repository, card::Card, model, state,
        (source, destination), id_var; kwargs...
    )

    cols = evaluate(repository, card, model, source => destination, id_var; kwargs...)
    return cols, state
end

"""
    report(repository::Repository, nodes::AbstractVector)

Create default reports for all `nodes` referring to a given `repository`.
Each node must be of type `Node`.
"""
function report(repository::Repository, nodes::AbstractVector)
    return report.(Ref(repository), get_card.(nodes), get_model.(nodes))
end

"""
    report(::Repository, ::Card, ::Any)

Overload this method (replacing `Card` with a specific card type)
to implement a default report for a given card type.

A report is a dictionary of plain JSON values. What the card learned in training goes under
`"training"`. Its size must not grow with the number of rows.
"""
report(::Repository, ::Card, ::Any) = StringDict()

"""
    report(
        repository::Repository, card::Card, model,
        table::AbstractString, id_var::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing
    )

Overload this method, rather than the one without `table`, for a card whose report describes what it
wrote in the run. `table` holds the outputs of the pipeline, and what is read from it goes under
`"evaluation"`. By default, `table` is ignored.
"""
function report(
        repository::Repository, card::Card, model,
        ::AbstractString, ::AbstractPrimaryKey;
        schema::Maybe{AbstractString} = nothing
    )
    return report(repository, card, model)
end

"""
    report(
        repository::Repository, nodes::AbstractVector,
        table::AbstractString, id_var::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing
    )

Create the reports of all `nodes` after a run on `table`, in the order of `nodes`.

Each report has the keys `"id"` and `"type"` of its card, `"training"`, `"evaluation"` and `"error"`,
next to any other key the card adds. The last three are empty when there is nothing to say. A report
that cannot be computed is logged and has the reason in `"error"`, as `{"message": ...}`: the
outputs of the run are valid without it. `"id"`, `"type"` and `"error"` are reserved.
"""
function report(
        repository::Repository, nodes::AbstractVector,
        table::AbstractString, id_var::AbstractPrimaryKey;
        schema::Maybe{AbstractString} = nothing
    )
    return map(node -> labelled_report(repository, node, table, id_var; schema), nodes)
end

function labelled_report(
        repository::Repository, node, table::AbstractString, id_var::AbstractPrimaryKey;
        schema::Maybe{AbstractString} = nothing
    )
    card = get_card(node)
    id, type = node.id, card_type(card)
    content, error = try
        report(repository, card, get_model(node), table, id_var; schema), StringDict()
    catch exception
        exception isa InterruptException && rethrow()
        @error "The report of card `$(id)` ($(type)) failed" exception = (exception, catch_backtrace())
        StringDict(), StringDict("message" => sprint(showerror, exception))
    end
    empty_sections = StringDict("training" => StringDict(), "evaluation" => StringDict())
    labels = StringDict("id" => id, "type" => type, "error" => error)
    return merge(empty_sections, content, labels)
end

"""
    visualize(repository::Repository, nodes::AbstractVector)

Create default visualizations for all `nodes` referring to a given `repository`.
Each node must be of type `Node`.
"""
function visualize(repository::Repository, nodes::AbstractVector)
    return visualize.(Ref(repository), get_card.(nodes), get_model.(nodes))
end

"""
    visualize(::Repository, ::Card, ::Any)

Overload this method (replacing `Card` with a specific card type)
to implement a default visualization for a given card type.
"""
visualize(::Repository, ::Card, ::Any) = nothing

## Define new cards using a global dictionary

struct CardSpec
    type::Type
    label::String
    settings::Any
end

"""
    CardSpec(type::Type, label::AbstractString; settings::Any = nothing)

Specification to register a given card type.
"""
function CardSpec(type::Type, label::AbstractString; settings::Any = nothing)
    return CardSpec(type, label, settings)
end

get_label(spec::CardSpec) = spec.label

get_type(spec::CardSpec) = spec.type

const CARD_SPECS = OrderedDict{String, CardSpec}()

get_spec(k::AbstractString) = CARD_SPECS[k]

"""
    register_card((key, spec)::Pair{<:AbstractString, CardSpec})

Register a card spec `spec` as the default card for string.
Seel [`CardSpec`](@ref).
"""
function register_card((key, spec)::Pair{<:AbstractString, CardSpec})
    CARD_SPECS[key] = spec
    return
end

## Metadata helpers

function _card_type(pred::F, ::Type{C})::String where {F, C <: Card}
    name = findfirst(pred ∘ get_type, CARD_SPECS)
    isnothing(name) && throw(ArgumentError("Could not find card spec for $(C)"))
    return name
end

card_type(c::C) where {C<:Card} = _card_type(Fix1(isa, c), C)
card_type(::Type{C}) where {C<:Card} = _card_type(Fix1(<:, C), C)

get_default_label(c::Card) = get_label(CARD_SPECS[card_type(c)])

function DashiBase.get_metadata(c::Card)
    d = to_config(c)
    d["type"] = card_type(c)
    return d
end

"""
    resolved_lists(card)::Dict{String, Any}

The columns each of `card`'s lists came to once its selectors were resolved, by list name — for
the lists a form needs spelled out, such as those whose columns may each be given a transform.
Empty for a card with none.
"""
resolved_lists(::Card) = StringDict()
