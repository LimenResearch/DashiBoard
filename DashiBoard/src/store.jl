## Store interface

"""
    AbstractStore

Supertype for where a deployment keeps trained weights and the sources only it can read. Set
one with the `store` keyword of `get_handlers`; without one, weights last a request and only
files load.

Subtypes must implement [`save_weights`](@ref), [`load_weights!`](@ref),
[`source_reader`](@ref) and [`write_outputs`](@ref).
"""
abstract type AbstractStore end

const STORE = ScopedValue{Maybe{AbstractStore}}(nothing)

"""
    save_weights(store::AbstractStore, run_id::Int64, nodes::AbstractVector{Pipelines.Node})

Keep the trained `nodes` of run `run_id`, after the run has evaluated them. Without a store, nothing.
"""
function save_weights end

save_weights(::Nothing, ::Any, ::Any) = nothing

"""
    load_weights!(store::AbstractStore, from_id::Int64, nodes::AbstractVector{Pipelines.Node})

Set on `nodes` the weights run `from_id` saved, before the run. Without a store it refuses,
rather than evaluate untrained nodes.
"""
function load_weights! end

load_weights!(::Nothing, from_id::Int64, ::Any) = throw(ArgumentError("run $(from_id) was named, but no store is set"))

"""
    source_reader(store::AbstractStore, source::StringDict) -> String

The relation `source` names, as a `FROM` expression the repository reads (a table of an attached
database, say), loaded through `DataIngestion.load_relation`. No default: without a store the
`load-source` route refuses first.
"""
function source_reader end

"""
    write_outputs(
        store::AbstractStore, repository::Repository, table::TableConfig, cols::AbstractVector{<:AbstractString},
        destination::StringDict, load::Maybe{LoadRecord}
    )

Write `cols` of the run's `table` to `destination`, after the run and before it is recorded.
A file's `"target"` is already checked (see [`output_destination`](@ref)), absolute and with its
folder made; write it with `DataIngestion.writer_options`. Any other destination is the store's
to read, with `load` saying where the source is. No default: the probe refuses a destination
without a store.
"""
function write_outputs end
