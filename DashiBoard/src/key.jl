## The record of a loaded table

# The key, its ties and NULLs, and the rows' origin are kept as the loaded table's comment: a
# reload replaces it with the table, it survives a restart, and a run reads it without a scan.

"""
    LoadRecord(; key_columns = String[], ties = 0, null = 0, files = String[], source = nothing)

What a table was loaded from and with: its `key_columns`, the rows sharing their key with
another row (`ties`) or holding a NULL in it (`null`), and its origin, `files` or `source`.
"""
@kwarg struct LoadRecord
    key_columns::Vector{String} = String[]
    ties::Int64 = 0
    null::Int64 = 0
    files::Vector{String} = String[]
    source::Maybe{StringDict} = nothing
end

@constructible LoadRecord

load_origin(load::LoadFiles) = (; files = data_path.(load.files.files))
load_origin(load::LoadSource) = (; load.source)

# Ties and NULLs among `key_columns` of `name`; none without a key.
function key_counts(repository::Repository, name::AbstractString, key_columns::AbstractVector{<:AbstractString})
    isempty(key_columns) && return (; ties = 0, null = 0)
    # `row(...)` so one column is a tuple too: `count(DISTINCT x)` would count NULLs as ties.
    cols = join((DuckDBUtils.to_sql(Symbol(c)) for c in key_columns), ", ")
    anynull = join(("$(DuckDBUtils.to_sql(Symbol(c))) IS NULL" for c in key_columns), " OR ")
    sql = "SELECT count(*) - count(DISTINCT row($(cols))) AS ties, count(*) FILTER (WHERE $(anynull)) AS null FROM $(name);"
    counts = DBInterface.execute(Tables.rowtable, repository, sql) |> only
    return (; counts.ties, counts.null)
end

"""
    write_load_record(repository, load::Union{LoadFiles, LoadSource}) -> LoadRecord

Keep the load's [`LoadRecord`](@ref) as its table's comment, once the table is filled, so a
failed load leaves the previous table with its own record.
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

# `nothing` for a table without a record.
function read_load_record(repository::Repository, (; table, schema)::TableConfig)
    sql = "SELECT comment FROM duckdb_tables() WHERE table_name = ? AND schema_name = ?;"
    rows = DBInterface.execute(Tables.rowtable, repository, sql, [table, something(schema, "main")])
    comment = isempty(rows) ? missing : only(rows).comment
    return ismissing(comment) || isempty(comment) ? nothing : LoadRecord(JSON.parse(comment))
end

"""
    key_issues(key::Maybe{LoadRecord}) -> Vector

Warnings `ties` and `null` at `/key_columns`, counts in `found`, for a key that does not
identify every row. A client that merges on the key decides whether to refuse.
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
