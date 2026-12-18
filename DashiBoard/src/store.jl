"""
    AbstractStore

Supertype for where a deployment keeps trained weights and the sources only it can read. Set
one with the `store` keyword of `get_handlers`; without one, weights last a request.

Subtypes must implement [`save_weights`](@ref) and [`load_weights!`](@ref).
"""
abstract type AbstractStore end

const STORE = ScopedValue{Maybe{AbstractStore}}(nothing)

# Helpers

maybe_save_weights(store::Maybe{AbstractStore}, n::Node) = isnothing(n.node_id) || save_weights(store, n)

maybe_load_weights!(store::Maybe{AbstractStore}, n::Node) = isnothing(n.from_id) || load_weights!(store, n)

# Interface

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

# Directory store

struct DirectoryStore <: AbstractStore
    path::String
end

node_path(store::DirectoryStore, id::Integer) = joinpath(store.path, string("node", "_", id))

save_weights(store::DirectoryStore, n::Node) = Pipelines.dashi_save_model(node_path(store, n.node_id), n)

load_weights!(store::DirectoryStore, n::Node) = Pipelines.dashi_load_model!(node_path(store, n.from_id), n)
