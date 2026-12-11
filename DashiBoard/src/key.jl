## The record of a loaded table

# The row id is numbered in the order of the load's `key_columns`, the columns that together
# identify one row. The key, how far it falls short of identifying rows (ties, NULLs) and where
# the rows came from are facts about the loaded table, so they are kept on it, as its comment: a
# reload replaces the table and its comment with it, the comment survives a restart with the
# database, and a run's probe and its registry read them without scanning the table.

"""
    LoadRecord(; key_columns = String[], ties = 0, null = 0, files = String[], source = nothing)

What a table was loaded from and with: the `key_columns` it was loaded with, the number of rows
sharing their values with another row (`ties`), the number of rows with a NULL among them
(`null`), and its origin, the data paths of a file load (`files`) or the `source` of a source
load. Counted and written once, at load.
"""
@kwarg struct LoadRecord
    key_columns::Vector{String} = String[]
    ties::Int64 = 0
    null::Int64 = 0
    files::Vector{String} = String[]
    source::Maybe{StringDict} = nothing
end

@constructible LoadRecord

# `key_columns` as a request gives them: absent, one column, or a list in numbering order.
function key_columns_of(spec::AbstractDict)
    key_columns = get(spec, "key_columns", String[])
    return key_columns isa AbstractString ? [key_columns] : Vector{String}(key_columns)
end

# The origin of a load, as `LoadRecord` keeps it.
load_origin(load::LoadFiles) = (; files = data_path.(load.files.files))
load_origin(load::LoadSource) = (; load.source)

# Ties and NULLs among `key_columns` of `name`; none without a key.
function key_counts(repository::Repository, name::AbstractString, key_columns::AbstractVector{<:AbstractString})
    isempty(key_columns) && return (; ties = 0, null = 0)
    # `row(...)` so one column counts as a tuple too: `count(DISTINCT x)` would skip NULLs and
    # count them as ties.
    cols = join((DuckDBUtils.to_sql(Symbol(c)) for c in key_columns), ", ")
    anynull = join(("$(DuckDBUtils.to_sql(Symbol(c))) IS NULL" for c in key_columns), " OR ")
    sql = "SELECT count(*) - count(DISTINCT row($(cols))) AS ties, count(*) FILTER (WHERE $(anynull)) AS null FROM $(name);"
    counts = DBInterface.execute(Tables.rowtable, repository, sql) |> only
    return (; counts.ties, counts.null)
end

"""
    write_load_record(repository, load::Union{LoadFiles, LoadSource}) -> LoadRecord

Count the ties and NULLs of `load.key_columns` in `load.table` and keep them, with the columns and
the load's origin, as the table's comment. Written on every load, key or not, once the table is
filled, so a load that fails leaves the previous table with its own record.
"""
function write_load_record(repository::Repository, load::Union{LoadFiles, LoadSource})
    (; table, schema) = load.table
    name = DuckDBUtils.in_schema(table, schema)
    counts = key_counts(repository, name, load.key_columns)
    record = LoadRecord(; load.key_columns, counts..., load_origin(load)...)
    comment = DuckDBUtils.to_sql(JSON.json(to_config(record)))
    DBInterface.execute(Returns(nothing), repository, "COMMENT ON TABLE $(name) IS $(comment);")
    return record
end

"""
    read_load_record(repository, (; table, schema)::TableConfig) -> Maybe{LoadRecord}

The record `write_load_record` kept on `table`; `nothing` for a table without one, loaded by
another tool or before loads were recorded.
"""
function read_load_record(repository::Repository, (; table, schema)::TableConfig)
    sql = "SELECT comment FROM duckdb_tables() WHERE table_name = ? AND schema_name = ?;"
    rows = DBInterface.execute(Tables.rowtable, repository, sql, [table, something(schema, "main")])
    comment = isempty(rows) ? missing : only(rows).comment
    return ismissing(comment) || isempty(comment) ? nothing : LoadRecord(JSON.parse(comment))
end

"""
    key_issues(key::Maybe{LoadRecord}) -> Vector

Warnings for a key that does not identify every row: `ties` and `null` at `/key_columns`, each
with its count in `found`. The run goes ahead; a client that merges on the key decides whether to
refuse it.
"""
function key_issues(key::Maybe{LoadRecord})
    isnothing(key) && return []
    cols = join(key.key_columns, ", ")
    warning(reason, found, message) = issue(; pointer = "/key_columns", reason, severity = "warning", found, message)
    issues = []
    key.ties > 0 && push!(issues, warning("ties", key.ties, "$(key.ties) rows repeat another row's key ($(cols))"))
    key.null > 0 && push!(issues, warning("null", key.null, "$(key.null) rows have a NULL in their key ($(cols))"))
    return issues
end

"""
    refuse_reserved(cols, pointer)

Refuse a source that already has a column named as the row id. Loaded, DuckDB would keep the
source's column under that name and rename the row id, and every join would silently use the
source's values. Thrown as a `RefusedError`: the route's `StructuredHandler` answers it, with its
kind.
"""
function refuse_reserved(cols::AbstractVector{<:AbstractString}, pointer::AbstractString)
    id_var = ID_VAR[]
    id_var in cols || return
    message = "column `$(id_var)` is reserved by DashiBoard; rename it before loading"
    throw(RefusedError([issue(; pointer, reason = "reserved", severity = "error", found = id_var, message)]))
end
