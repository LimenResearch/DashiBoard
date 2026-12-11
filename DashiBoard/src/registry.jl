## Registry interface

"""
    AbstractRegistry

Supertype for what a deployment records about runs, and where it looks them up. Set one with the
`registry` keyword of `get_handlers`; without one, runs have no id, nothing is recorded, and no
run can be named as `from_id`.

Subtypes must implement [`issue_run_id`](@ref), [`run_record`](@ref) and [`log_eval`](@ref).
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
    run_record(registry::AbstractRegistry, run_id::Int64) -> Maybe{RunRecord}

What the registry recorded of run `run_id`, as a [`RunRecord`](@ref), or `nothing` when the
registry does not know the run. This is the whole of what DashiBoard asks of a recorded run, once
per request: whether a run naming it as `from_id` may take its weights (`trained`), the pipeline
it then runs, the key it warns about, and what `get-run` answers. Without a registry no run can be
named.
"""
function run_record end

run_record(::Nothing, ::Int64) = nothing

"""
    log_eval(
        registry::AbstractRegistry, run_id::Int64,
        select::SelectData, run::RunPipeline, probe, result::Result, load::Maybe{LoadRecord};
        trained::Bool
    )

Record run `run_id` once it has finished: the one call a registry gets per run. `select` is the
selection its rows were made by. `trained` is what to record as the run's `trained`: whether it
trained and its weights were kept, so a later run may name it as `from_id`; DashiBoard decides it,
as it alone knows whether a store is set. `probe` is the run's probe (its
`output_vars` are what the run produced), `run.destination` is where the outputs go, passed
through unread, and `load` is the record of the table the run's rows were selected from, read
from the table itself so that it survives a restart. `load` is `nothing` for a table loaded
without a record (by another tool, say): a registry that needs it throws, and the run answers as
kind `record`. Without a registry, nothing is recorded.
"""
function log_eval end

log_eval(::Nothing, ::Any...; kwargs...) = nothing
