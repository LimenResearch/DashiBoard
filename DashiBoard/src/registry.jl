## Registry interface

"""
    AbstractRegistry

Supertype for what a deployment records about runs, and where it looks them up. Set one with the
`registry` keyword of `get_handlers`; without one, runs have no id unless the caller names one,
and nothing is recorded.

Subtypes must implement [`issue_run_id`](@ref), [`log_load`](@ref), [`log_select`](@ref),
[`log_train`](@ref) and [`log_eval`](@ref).
"""
abstract type AbstractRegistry end

const REGISTRY = ScopedValue{Maybe{AbstractRegistry}}(nothing)

"""
    issue_run_id(registry::AbstractRegistry) -> Int64

The id of a run the caller did not name, issued when the run starts. `nothing` without a registry.
"""
function issue_run_id end

issue_run_id(::Nothing) = nothing

"""
    log_load(
        registry::AbstractRegistry, run_id::Maybe{Int64},
        load::Union{LoadFiles, LoadSource}, summaries::Vector{VariableSummary}
    )

Record that `load.table` was loaded. A load names a run only if the caller sent one: several runs
follow one load. Without a registry, nothing is recorded.
"""
function log_load end

log_load(::Nothing, ::Any...) = nothing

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
        select::SelectData, run::RunPipeline, probe, result::Result
    )

Record that run `run_id` evaluated its pipeline: its last step. `probe` is the run's probe (its
`output_vars` are what the run produced), and `run.destination` is where the outputs go, passed
through unread. Without a registry, nothing is recorded.
"""
function log_eval end

log_eval(::Nothing, ::Any...) = nothing
