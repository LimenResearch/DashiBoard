"""
    AbstractStore

Supertype for where a deployment keeps trained weights and the sources only it can read. Set
one with the `store` keyword of `get_handlers`; without one, weights last a request.

Subtypes must implement [`save_weights`](@ref) and [`load_weights!`](@ref).
"""
abstract type AbstractStore end

const STORE = ScopedValue{Maybe{AbstractStore}}(nothing)

"""
    save_weights(store::AbstractStore, node::Node)

Keep the weights of a trained `node`, after it has evaluated them. Without a store, nothing.
"""
function save_weights end

save_weights(::Nothing, ::Node) = nothing

"""
    load_weights!(store::AbstractStore, node::Node)

Set on `nodes` the weights from node `from_node_id`.
Without a store it refuses, rather than evaluate untrained nodes.
"""
function load_weights! end

load_weights!(::Nothing, n::Node) = throw(ArgumentError("node $(n.from_id) was named, but no store is set"))
