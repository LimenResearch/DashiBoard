## Store interface

"""
    AbstractStore

Supertype for where a deployment keeps what outlives a request: trained weights, and sources only
it can read. Set one with the `store` keyword of `get_handlers`; without one, weights last as long
as the request and only files load.

Subtypes must implement [`save_weights`](@ref), [`load_weights!`](@ref),
[`source_columns`](@ref), [`load_data!`](@ref) and [`write_outputs`](@ref).
"""
abstract type AbstractStore end

const STORE = ScopedValue{Maybe{AbstractStore}}(nothing)

"""
    save_weights(store::AbstractStore, run_id::Int64, nodes::AbstractVector{Pipelines.Node})

Keep the trained `nodes` of run `run_id`, after the run has evaluated them. Without a store,
nothing is kept.
"""
function save_weights end

save_weights(::Nothing, ::Any, ::Any) = nothing

"""
    load_weights!(store::AbstractStore, from_id::Int64, nodes::AbstractVector{Pipelines.Node})

Set on `nodes` the weights run `from_id` saved, before the run trains or evaluates them. Without a
store there is nothing to load from, so a request naming a run is refused rather than evaluated
with untrained nodes.
"""
function load_weights! end

load_weights!(::Nothing, from_id::Int64, ::Any) = throw(ArgumentError("run $(from_id) was named, but no store is set"))

"""
    source_columns(store::AbstractStore, repository::Repository, source::StringDict) -> Vector{String}

The column names of `source`, read by the store without loading it, so a source that already has a
column named as the row id is refused before anything loads. No default, as for `load_data!`.
"""
function source_columns end

"""
    load_data!(
        store::AbstractStore, repository::Repository, source::StringDict, table::AbstractString;
        schema::Maybe{AbstractString}, row_number::AbstractString, key_columns::AbstractVector{<:AbstractString}
    )

Fill `table` of `repository` from `source`, which only the store reads. `row_number` names the row
id column, numbered in the order of `key_columns`, as `DataIngestion.load_files` numbers it with
`order_by`. Without a store the `load-source` route refuses before anything loads, so there is no
default.
"""
function load_data! end

"""
    write_outputs(
        store::AbstractStore, repository::Repository, table::TableConfig, cols::AbstractVector{<:AbstractString},
        destination::StringDict, load::Maybe{LoadRecord}
    )

Write the columns `cols` of the run's `table` to `destination`, after the run and before it is
recorded. `destination` is the request's, checked (see [`output_destination`](@ref)): a file's
`"destination"` is an absolute path in the data directory, its folder made, and nothing is there
unless the request said `overwrite`; written with `DataIngestion.writer_options`. Any other
destination is the store's to read, with `load`, the record of the table the run read, to say
where its source is. Without a store, a request with a destination is refused in the probe, so
there is no default.
"""
function write_outputs end
