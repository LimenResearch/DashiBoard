## Callbacks

const LOAD_CALLBACK = ScopedValue{Vector{Any}}(Any[])
const SELECT_CALLBACK = ScopedValue{Vector{Any}}(Any[])
const TRAIN_CALLBACK = ScopedValue{Vector{Any}}(Any[])
const EVAL_CALLBACK = ScopedValue{Vector{Any}}(Any[])

"""
    Callbacks(; load = [], select = [], train = [], eval = [])

What follows a run as it happens, set with the `callbacks` keyword of `get_handlers`. Each event
holds a list of functions, called in order with the run's id first: `f(run_id)` after the load and
after the selection, `f(run_id, node)` after a node trains, `f(run_id, node, output_names)` after it
evaluates. Train and eval call them from several threads at once.
"""
@kwarg struct Callbacks
    load::Vector{Any} = Any[]
    select::Vector{Any} = Any[]
    train::Vector{Any} = Any[]
    eval::Vector{Any} = Any[]
end

# One event's callbacks bound to one run: calling it calls each in order with the run's id first.
struct RunCallback
    callbacks::Vector{Any}
    run_id::Maybe{Int64}
end

(rc::RunCallback)(args...) = foreach(f -> f(rc.run_id, args...), rc.callbacks)
