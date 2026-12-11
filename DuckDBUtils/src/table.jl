"""
    to_sql(x; dialect::SQLDialect = SQLDialect(:duckdb))

Convert a julia value `x` to its SQL representation in the given dialect.
"""
to_sql(x; dialect::SQLDialect = SQLDialect(:duckdb)) = render(dialect, LIT(x))

"""
    in_schema(name::AbstractString, schema::Union{AbstractString, Nothing})

Utility to create a name to refer to a table within the schema.

For instance

```julia-repl
julia> print(in_schema("tbl", nothing))
"tbl"
julia> print(in_schema("tbl", "schm"))
"schm"."tbl"
```
"""
function in_schema end

in_schema(name::AbstractString, ::Nothing) = String(to_sql(Symbol(name)))

in_schema(name::AbstractString, schema::AbstractString) = join(to_sql.(Symbol.((schema, name))), ".")

function regularize(
        repository::Repository,
        node::Union{AbstractString, SQLNode},
        params::Params = NamedTuple();
        schema::Union{AbstractString, Nothing} = nothing,
        warn::Bool = true
    )

    query, ps = if node isa AbstractString
        if warn && !isnothing(schema)
            @warn "Schema will be ignored when `query` is a SQL string"
        end
        node, params
    else
        if !isa(params, NamedParams)
            throw(ArgumentError("Named parameters are required when `node::SQLNode`"))
        end
        catalog = get_catalog(repository; schema)
        render_params(catalog, node, params)
    end
    return repository, query, ps
end

to_nrow(x)::Int64 = only(x).Count

function table_creation_summary(x, virtual::Bool = false)
    # return nothing for views, row count otherwise
    return virtual ? nothing : (; Count = to_nrow(x))
end

"""
    replace_table(
        repository::Repository,
        query::Union{AbstractString, SQLNode}
        [params,]
        name::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing,
        virtual::Bool = false
    )

Replace table `name` in schema `schema` in `repository.db` with the result of a given
`query` with optional parameters `params`.

Use `virtual = true` to replace a view instead of a table.

!!! note
    If `query` is an `AbstractString`, the `schema` does not apply to the `query`, only to the `name`.
    If `query` is a `SQLNode`, the `schema` appplies both to the `query` and the `name`.
"""
function replace_table(args...; schema::Union{AbstractString, Nothing} = nothing, virtual::Bool = false)
    name::AbstractString = last(args)
    repository, query, params = regularize(front(args)...; schema, warn = false)
    sql = string(
        "CREATE OR REPLACE",
        " ",
        virtual ? "VIEW" : "TABLE",
        " ",
        in_schema(name, schema),
        " AS\n",
        query
    )
    return DBInterface.execute(Fix2(table_creation_summary, virtual), repository, sql, params)
end

"""
    export_table(
        repository::Repository,
        query::Union{AbstractString, SQLNode}
        [params,]
        path::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing,
        options...
    )

Export to `path` (with options `options`) the result of a given `query` with
optional parameters `params` in schema `schema` in `repository.db`.

Each option is written as `name value`, with `value` as an SQL literal, so a string option such as
`delimiter = "\t"` reaches `COPY` quoted.
"""
function export_table(args...; schema::Union{AbstractString, Nothing} = nothing, options...)
    path::AbstractString = last(args)
    repository, query, params = regularize(front(args)...; schema, warn = true)

    option_strs = [string(k, " ", to_sql(v)) for (k, v) in pairs(options)]

    sql = sprint() do io
        print(io, "COPY", " ", "(", query, ")", " TO ", to_sql(path))
        if !isempty(option_strs)
            print(io, " ", "(")
            join(io, option_strs, ", ")
            print(io, ")")
        end
        print(io, ";")
    end

    return DBInterface.execute(table_creation_summary, repository, sql, params)
end

"""
    delete_table(
        repository::Repository,
        name::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing,
        virtual::Bool = false,
        file_based::Bool = false,
    )

Delete table `name` in schema `schema` in `repository.db`.

Use `virtual = true` to delete a view instead of a table.

Use `file_based = true` to delete a locally saved table.
If `file_based = true` is set, the `virtual` argument is ignored.
"""
function delete_table(
        repository::Repository,
        name::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing,
        virtual::Bool = false,
        file_based::Bool = false
    )

    if file_based
        rm(get_scratch_file(name), force = true)
    else
        sql = string(
            "DROP",
            " ",
            virtual ? "VIEW" : "TABLE",
            " IF EXISTS ",
            in_schema(name, schema)
        )
        DBInterface.execute(Returns(nothing), repository, sql)
    end

    return
end

"""
    with_view(f, repository::Repository, table)

Register `table` under an automatically generated name `name`, apply `f(name)`,
and then unregister the table.

!!! note
    Currently passing a non-default `schema` is not supported in `with_view`.
"""
function with_view(f, repository::Repository, table)
    return with_table_name(repository, virtual = true, cleanup = false) do tmp_name
        # Temporarily register table
        register_table(repository, table, tmp_name)
        try
            f(tmp_name)
        finally
            unregister_table(repository, tmp_name)
        end
    end
end

"""
    load_table(
        repository::Repository,
        table,
        name::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing
    )

Load a Julia table `table` as `name` in schema `schema` in `repository.db`.
"""
function load_table(
        repository::Repository, table, name::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing
    )
    return with_view(repository, table) do tempname
        # No need to escape `tempname` as we generate it
        replace_table(repository, string("FROM \"", tempname, "\";"), name; schema)
    end
end

"""
    initialize_table(
        repository::Repository,
        colnames, coltypes,
        name::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing
    )

Initialize a Julia table `table` as `name` in schema `schema` in `repository.db`
with column names `colnames` and column types `coltypes`.
"""
function initialize_table(
        repository::Repository, colnames, coltypes, name::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing
    )
    tbl = OrderedDict{String, Vector}()
    for (colname, coltype) in zip(colnames, coltypes)
        tbl[colname] = coltype[]
    end
    return load_table(repository, tbl, name; schema)
end

"""
    with_table(f, repository::Repository, table; schema::Union{AbstractString, Nothing} = nothing)

Load `table` under an automatically generated name `name`, apply `f(name)`,
and then delete the table.
"""
function with_table(f, repository::Repository, table; schema::Union{AbstractString, Nothing} = nothing)
    return with_table_name(repository; schema) do tmp_name
        load_table(repository, table, tmp_name; schema)
        f(tmp_name) # `with_table_name` cleans up automatically
    end
end

"""
    colnames(repository::Repository, table::AbstractString; schema::Union{AbstractString, Nothing} = nothing)

Return list of columns for a given table.
"""
function colnames(
        repository::Repository, table::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing
    )
    catalog = get_catalog(repository; schema)
    return String[string(k) for (k, _) in catalog[table]]
end

"""
    coltypes(repository::Repository, table::AbstractString; schema::Union{AbstractString, Nothing} = nothing)

Return the columns of a given table with their types, as `(; name, type)` pairs in table order,
read from `information_schema.columns`: a catalogue lookup, not a pass over the table.
"""
function coltypes(
        repository::Repository, table::AbstractString;
        schema::Union{AbstractString, Nothing} = nothing
    )
    schema_sql = isnothing(schema) ? "current_schema()" : to_sql(schema)
    sql = """
    SELECT column_name, data_type FROM information_schema.columns
    WHERE table_name = $(to_sql(table)) AND table_schema = $(schema_sql)
    ORDER BY ordinal_position;
    """
    (; column_name, data_type) = DBInterface.execute(Tables.columntable, repository, sql)
    return [(; name = String(n), type = String(t)) for (n, t) in zip(column_name, data_type)]
end
