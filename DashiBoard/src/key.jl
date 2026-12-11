## The key of a loaded table

# The row id is numbered in the order of the load's `key_columns`, the columns that together
# identify one row. The key and how far it falls short of identifying rows (ties, NULLs) are facts
# about the loaded table, so they are kept on it, as its comment: a reload replaces the table and
# its comment with it, and a run's probe reads them without scanning the table.

"""
    TableKey(; key_columns, ties, null)

The `key_columns` a table was loaded with, the number of rows sharing their values with another
row (`ties`) and the number of rows with a NULL among them (`null`). Counted once, at load.
"""
@kwarg struct TableKey
    key_columns::Vector{String}
    ties::Int64
    null::Int64
end

@constructible TableKey

# `key_columns` as a request gives them: absent, one column, or a list in numbering order.
function key_columns_of(spec::AbstractDict)
    key_columns = get(spec, "key_columns", String[])
    return key_columns isa AbstractString ? [key_columns] : Vector{String}(key_columns)
end

"""
    write_key(repository, (; table, schema)::TableConfig, key_columns) -> TableKey

Count the ties and NULLs of `key_columns` in `table` and keep them, with the columns, as the
table's comment.
"""
function write_key(repository::Repository, (; table, schema)::TableConfig, key_columns::AbstractVector{<:AbstractString})
    name = DuckDBUtils.in_schema(table, schema)
    # `row(...)` so one column counts as a tuple too: `count(DISTINCT x)` would skip NULLs and
    # count them as ties.
    cols = join((DuckDBUtils.to_sql(Symbol(c)) for c in key_columns), ", ")
    anynull = join(("$(DuckDBUtils.to_sql(Symbol(c))) IS NULL" for c in key_columns), " OR ")
    sql = "SELECT count(*) - count(DISTINCT row($(cols))) AS ties, count(*) FILTER (WHERE $(anynull)) AS null FROM $(name);"
    counts = DBInterface.execute(Tables.rowtable, repository, sql) |> only
    key = TableKey(; key_columns, ties = counts.ties, null = counts.null)
    comment = DuckDBUtils.to_sql(JSON.json(to_config(key)))
    DBInterface.execute(Returns(nothing), repository, "COMMENT ON TABLE $(name) IS $(comment);")
    return key
end

"""
    read_key(repository, (; table, schema)::TableConfig) -> Maybe{TableKey}

The key `write_key` kept on `table`; `nothing` for a table loaded without `key_columns`.
"""
function read_key(repository::Repository, (; table, schema)::TableConfig)
    sql = "SELECT comment FROM duckdb_tables() WHERE table_name = ? AND schema_name = ?;"
    rows = DBInterface.execute(Tables.rowtable, repository, sql, [table, something(schema, "main")])
    comment = isempty(rows) ? missing : only(rows).comment
    return ismissing(comment) || isempty(comment) ? nothing : TableKey(JSON.parse(comment))
end

"""
    key_issues(key::Maybe{TableKey}) -> Vector

Warnings for a key that does not identify every row: `ties` and `null` at `/key_columns`, each
with its count in `found`. The run goes ahead; a client that merges on the key decides whether to
refuse it.
"""
function key_issues(key::Maybe{TableKey})
    isnothing(key) && return []
    cols = join(key.key_columns, ", ")
    issue(reason, found, message) = (;
        pointer = "/key_columns", reason, severity = "warning", found,
        allowed = nothing, missing = String[], related = String[], message,
    )
    issues = []
    key.ties > 0 && push!(issues, issue("ties", key.ties, "$(key.ties) rows repeat another row's key ($(cols))"))
    key.null > 0 && push!(issues, issue("null", key.null, "$(key.null) rows have a NULL in their key ($(cols))"))
    return issues
end

"""
    refuse_reserved(cols, pointer)

Refuse a source that already has a column named as the row id. Loaded, DuckDB would keep the
source's column under that name and rename the row id, and every join would silently use the
source's values.
"""
function refuse_reserved(cols::AbstractVector{<:AbstractString}, pointer::AbstractString)
    id_var = ID_VAR[]
    id_var in cols || return
    message = "column `$(id_var)` is reserved by DashiBoard; rename it before loading"
    issue = (;
        pointer, reason = "reserved", severity = "error", found = id_var,
        allowed = nothing, missing = String[], related = String[], message,
    )
    failure = (; kind = "load", errors = [message], issues = [issue])
    throw(DashiBase.StructuredException(to_config(failure)))
end
