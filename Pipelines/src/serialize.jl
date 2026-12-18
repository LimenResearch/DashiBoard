function dashi_serialize_model end
function dashi_serialize_state end

function dashi_deserialize_model end
function dashi_deserialize_state end

dashi_serialize_model(path::AbstractString, ::Card, model) = save_object(path, model)
dashi_serialize_state(path::AbstractString, ::Card, state) = save_object(path, state)

dashi_deserialize_model(path::AbstractString, ::Card) = load_object(path)
dashi_deserialize_state(path::AbstractString, ::Card) = load_object(path)

dashi_save_model(path::AbstractString, node::Node) = dashi_serialize_model(path, get_card(node), get_model(node))
dashi_save_state(path::AbstractString, node::Node) = dashi_serialize_state(path, get_card(node), get_state(node))

dashi_load_model!(path::AbstractString, node::Node) = set_model!(node, dashi_deserialize_model(path, get_card(node)))
dashi_load_state!(path::AbstractString, node::Node) = set_state!(node, dashi_deserialize_state(path, get_card(node)))
