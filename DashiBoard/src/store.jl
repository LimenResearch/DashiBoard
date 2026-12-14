"""
    AbstractStore

Supertype for where a deployment keeps trained weights and the sources only it can read. Set
one with the `store` keyword of `get_handlers`; without one, weights last a request.

Subtypes must implement [`save_weights`](@ref) and [`load_weights!`](@ref).
"""
abstract type AbstractStore end

const STORE = ScopedValue{Maybe{AbstractStore}}(nothing)

"""
    save_weights(store::AbstractStore, run_id::Integer, nodes::AbstractVector{Pipelines.Node})

Keep the trained `nodes` of run `run_id`, after the run has evaluated them. Without a store, nothing.
"""
function save_weights end

save_weights(::Nothing, ::Integer, ::Any) = nothing

"""
    load_weights!(store::AbstractStore, from_id::Integer, nodes::AbstractVector{Pipelines.Node})

Set on `nodes` the weights run `from_id` saved, before the run. Without a store it refuses,
rather than evaluate untrained nodes.
"""
function load_weights! end

load_weights!(::Nothing, from_id::Integer, ::Any) = throw(ArgumentError("run $(from_id) was named, but no store is set"))
