# The two places a deployment plugs into a run: a store, where weights and external sources live,
# and a registry, where what happened is recorded and looked up. Neither is set by default, and
# without them every route behaves as it does with no plugin at all.

"""
    abstract type AbstractStore end

Where a deployment keeps what outlives a request. A subtype implements:

- `save_weights``(store, run_id, nodes)`, called after a training run;
- `load_weights!``(store, from_id, nodes)`, called before a run that names an earlier one;
- `load_data!``(store, repository, source, table; schema, row_number)`, called by a load
  that names a source of the store instead of files.

Set through the `store` keyword of `get_handlers`.
"""
abstract type AbstractStore end

"""
    abstract type AbstractRegistry end

What a deployment records about the runs, and where it looks them up. A subtype implements:

- `issue_run_id``(registry)`, the id of a run the caller did not name;
- `log_load`, `log_select`, `log_train`, `log_eval`, each called
  with the run's id after the step it names.

Set through the `registry` keyword of `get_handlers`.
"""
abstract type AbstractRegistry end

const STORE = ScopedValue{Maybe{AbstractStore}}(nothing)
const REGISTRY = ScopedValue{Maybe{AbstractRegistry}}(nothing)

"""
    save_weights(store, run_id, nodes)

Keep the trained `nodes` of run `run_id`. Without a store, nothing is kept: the weights last as long
as the request.
"""
function save_weights end

save_weights(::Nothing, ::Any, ::Any) = nothing

"""
    load_weights!(store, from_id, nodes)

Set on `nodes` the weights run `from_id` saved. Without a store there is nothing to load from, so a
request naming a run is refused rather than evaluated with untrained nodes.
"""
function load_weights! end

load_weights!(::Nothing, from_id, ::Any) = throw(ArgumentError("run $(from_id) was named, but no store is set"))

"""
    load_data!(store, repository, source, table; schema, row_number)

Fill `table` of `repository` from `source`, which the store alone reads. `row_number` names the row
id column, as in `DataIngestion.load_files`. Without a store, a source is refused: only files can
be loaded.
"""
function load_data! end

load_data!(::Nothing, ::Any, ::Any, ::Any; _...) = throw(ArgumentError("a source was named, but no store is set"))

"""
    issue_run_id(registry)

A new run id, for a run the caller did not name. `nothing` without a registry.
"""
function issue_run_id end

issue_run_id(::Nothing) = nothing

"""
    log_load(registry, run_id, args...)

Record that the source table of run `run_id` was loaded. Without a registry, nothing is recorded.
"""
function log_load end

"""
    log_select(registry, run_id, args...)

Record that the selection of run `run_id` was made. Without a registry, nothing is recorded.
"""
function log_select end

"""
    log_train(registry, run_id, args...)

Record that run `run_id` trained its pipeline. Without a registry, nothing is recorded.
"""
function log_train end

"""
    log_eval(registry, run_id, args...)

Record that run `run_id` evaluated its pipeline: its last step. Without a registry, nothing is
recorded.
"""
function log_eval end

log_load(::Nothing, ::Any...) = nothing
log_select(::Nothing, ::Any...) = nothing
log_train(::Nothing, ::Any...) = nothing
log_eval(::Nothing, ::Any...) = nothing
