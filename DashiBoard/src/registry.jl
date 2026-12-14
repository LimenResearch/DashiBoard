## Registry interface

"""
    AbstractRegistry

Supertype for where a deployment records runs. Set one with the `registry` keyword of
`get_handlers`; without one, runs have no id, nothing is recorded, and no run can be `from_id`.

Subtypes must implement [`issue_run_id`](@ref), [`run_record`](@ref) and [`log_eval`](@ref).
Loads are not logged: their [`LoadRecord`](@ref) is given to [`log_eval`](@ref).
"""
abstract type AbstractRegistry end

const REGISTRY = ScopedValue{Maybe{AbstractRegistry}}(nothing)

"""
    issue_run_id(registry::AbstractRegistry) -> Int64

The id of a run, issued when it starts; the registry is the only issuer. `nothing` without one.
"""
function issue_run_id end

issue_run_id(::Nothing) = nothing

"""
    run_record(registry::AbstractRegistry, run_id::Int64) -> Maybe{RunRecord}

What the registry recorded of run `run_id`, or `nothing` when it does not know the run. Asked
once per request, it is all DashiBoard reads of a recorded run. `nothing` without a registry.
"""
function run_record end

run_record(::Nothing, ::Int64) = nothing

"""
    log_eval(
        registry::AbstractRegistry, run_id::Int64,
        select::SelectData, run::RunPipeline, probe, result::Result, load::Maybe{LoadRecord};
        trained::Bool
    )

Record run `run_id` once it has finished: the one call a registry gets per run. `trained` is
what to record: whether its weights were kept for a later `from_id`. `probe.output_vars` are what
the run produced, `run.destination` is passed through unread, and `load` is the record of the
loaded table, `nothing` when it has none: a registry that needs it throws, answered as kind
`record`. Without a registry, nothing is recorded.
"""
function log_eval end

log_eval(::Nothing, ::Any...; kwargs...) = nothing
