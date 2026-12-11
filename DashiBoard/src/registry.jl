## Registry interface

"""
    AbstractRegistry

Supertype for what a deployment records about runs, and where it looks them up. Set one with the
`registry` keyword of `get_handlers`; without one, runs have no id, nothing is recorded, and no
run can be named as `from_id`.

Subtypes must implement [`issue_run_id`](@ref), [`is_trained`](@ref),
[`run_record`](@ref), [`log_select`](@ref), [`log_train`](@ref) and [`log_eval`](@ref).
A load belongs to no run and is not logged: what a run's rows were loaded from is kept on the
loaded table (see [`LoadRecord`](@ref)), and given to [`log_eval`](@ref).
"""
abstract type AbstractRegistry end

const REGISTRY = ScopedValue{Maybe{AbstractRegistry}}(nothing)

"""
    issue_run_id(registry::AbstractRegistry) -> Int64

The id of a run, issued when it starts: the registry is the only issuer, so no two runs share one.
`nothing` without a registry.
"""
function issue_run_id end

issue_run_id(::Nothing) = nothing

"""
    is_trained(registry::AbstractRegistry, run_id::Int64) -> Bool

Whether run `run_id` was recorded as trained, so that a later run can take its weights. Without a
registry no run can be named.
"""
function is_trained end

is_trained(::Nothing, ::Int64) = false

"""
    run_record(registry::AbstractRegistry, run_id::Int64) -> Maybe{StringDict}

What the registry recorded of run `run_id`: its `nodes`, `groups` and `filters`, the `key_columns`
of the load it read, whether it `trained`, and the run it took weights `from`. An evaluation
naming it takes its pipeline from here, and is warned when its own rows are keyed otherwise.
`nothing` when the registry does not know the run.
"""
function run_record end

run_record(::Nothing, ::Int64) = nothing

"""
    log_select(registry::AbstractRegistry, run_id::Int64, select::SelectData)

Record the selection run `run_id` was made on. Without a registry, nothing is recorded.
"""
function log_select end

log_select(::Nothing, ::Any...) = nothing

"""
    log_train(registry::AbstractRegistry, run_id::Int64, run::RunPipeline)

Record that run `run_id` trained its pipeline, once it has also evaluated it. Without a registry,
nothing is recorded.
"""
function log_train end

log_train(::Nothing, ::Any...) = nothing

"""
    log_eval(
        registry::AbstractRegistry, run_id::Int64,
        select::SelectData, run::RunPipeline, probe, result::Result, load::Maybe{LoadRecord}
    )

Record that run `run_id` evaluated its pipeline: its last step. `probe` is the run's probe (its
`output_vars` are what the run produced), `run.destination` is where the outputs go, passed
through unread, and `load` is the record of the table the run's rows were selected from, read
from the table itself so that it survives a restart. `load` is `nothing` for a table loaded
without a record (by another tool, say): a registry that needs it throws, and the run answers as
kind `record`. Without a registry, nothing is recorded.
"""
function log_eval end

log_eval(::Nothing, ::Any...) = nothing
