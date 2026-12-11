const DEFAULT_READERS = Dict(
    "csv" => csv_reader,
    "tsv" => csv_reader,
    "txt" => csv_reader,
    "json" => json_reader,
    "parquet" => parquet_reader,
)

# What `COPY` is told to write each format a table is exported to. A `tsv` is a `csv` with a tab
# delimiter; a `txt` has no delimiter of its own, so it is read but never written.
const DEFAULT_WRITERS = Dict(
    "csv" => (; format = "csv"),
    "tsv" => (; format = "csv", delimiter = "\t"),
    "json" => (; format = "json"),
    "parquet" => (; format = "parquet"),
)

const TABLE_NAMES = (
    source = "source",
    selection = "selection",
)

function to_format(s::AbstractString)
    _, ext = splitext(s)
    return lstrip(ext, '.')
end

function list_formats()
    items = string.("- `", keys(DEFAULT_READERS), "`")
    return join(items, ",\n")
end

"""
    is_supported(file::AbstractString)

Denote whether a file is of one of the available formats:
$(list_formats()).
"""
is_supported(file::AbstractString) = haskey(DEFAULT_READERS, to_format(file))

"""
    is_writable(file::AbstractString)

Denote whether a table can be exported to `file`, in one of the formats a load reads back:
$(join(string.("- `", keys(DEFAULT_WRITERS), "`"), ",\n")).
"""
is_writable(file::AbstractString) = haskey(DEFAULT_WRITERS, to_format(file))

"""
    writer_options(file::AbstractString)

The `COPY` options that write `file` in the format its extension names, as keywords for
`DuckDBUtils.export_table`. Only for a file that [`is_writable`](@ref).
"""
writer_options(file::AbstractString) = DEFAULT_WRITERS[to_format(file)]

function _acceptable_paths!(
        paths, base_dir::AbstractString, crumbs::AbstractString...;
        acceptable_dir, acceptable_file, sort::Bool
    )
    root::String = joinpath(base_dir, crumbs...)
    for name in readdir(root)
        is_dir = isdir(joinpath(root, name))
        is_dir && acceptable_dir(name) && _acceptable_paths!(
            paths, base_dir, joinpath(crumbs..., name);
            acceptable_dir, acceptable_file, sort
        )
        !is_dir && acceptable_file(name) && push!(paths, joinpath(crumbs..., name))
    end
    return paths
end

"""
    acceptable_paths(
        base_dir::AbstractString = DATA_DIR[];
        acceptable_dir = Returns(true),
        acceptable_file = DataIngestion.is_supported,
        sort::Bool = true
    )

List of relative paths corresponding to supported files within a directory (defaults to `DATA_DIR[]`).
"""
function acceptable_paths(
        base_dir::AbstractString = DATA_DIR[];
        acceptable_dir = Returns(true),
        acceptable_file = is_supported,
        sort::Bool = true
    )
    return _acceptable_paths!(String[], base_dir; acceptable_dir, acceptable_file, sort)
end

"""
    data_path(path::AbstractString)::String

Generate a file path as relative to `DataIngestion.DATA_DIR[]`.
"""
data_path(path::AbstractString)::String = abspath(DATA_DIR[], path)

"""
    file_columns(repository::Repository, files::AbstractVector{<:AbstractString}; format, kwargs...)

The column names `load_files` would load from `files`, read from the files' schema without loading
them, so a caller can refuse a table before anything is written. Takes `load_files`' reader
keywords.
"""
function file_columns(
        repository::Repository,
        files::AbstractVector{<:AbstractString};
        format::AbstractString = to_format(first(files)),
        kwargs...
    )
    reader = DEFAULT_READERS[format](files; kwargs...)
    described = DBInterface.execute(Tables.columntable, repository, "DESCRIBE FROM $(reader);")
    return collect(String, described.column_name)
end

"""
    load_files(
        repository::Repository,
        files::AbstractVector{<:AbstractString},
        table = "$(TABLE_NAMES.source)";
        format::AbstractString,
        schema::Union{AbstractString, Nothing} = nothing,
        virtual::Bool = false,
        filename::Union{AbstractString, Nothing} = nothing,
        kwargs...
    )

Load `files` into a table called `table` (defaults to "$(TABLE_NAMES.source)")
within the schema `schema` (defaults to main schema) inside `repository.db`,
where `repository` is a [`Repository`](@ref).

The format is inferred or can be passed explicitly. The following formats are supported:
$(list_formats()).

Use `virtual = true` to load the data lazily as a view (especially useful for Parquet files).
Use `filename = "some_name"` to store the parsed filename (without extension) as a new column `some_name`.
Use `row_number = "some_name"` to store the row number as a new column `some_name`.
Rows are numbered in the order of the columns `order_by`, in list order, when given; otherwise in
the order they are read, which DuckDB does not guarantee.

The remaining keyword arguments are forwarded to the reader for the given format.
"""
function load_files(
        repository::Repository,
        files::AbstractVector{<:AbstractString},
        table::AbstractString = TABLE_NAMES.source;
        format::AbstractString = to_format(first(files)),
        schema::Maybe{AbstractString} = nothing,
        virtual::Bool = false,
        filename::Maybe{AbstractString} = nothing,
        row_number::Maybe{AbstractString} = nothing,
        order_by::AbstractVector{<:AbstractString} = String[],
        kwargs...
    )

    if isnothing(row_number) && !isempty(order_by)
        throw(ArgumentError("`order_by` orders the row number: it needs `row_number`"))
    end

    # Note: we avoid parameters as otherwise we could not create views
    # due to https://github.com/duckdb/duckdb/issues/13069
    reader = DEFAULT_READERS[format](files; kwargs...)

    sql = sprint() do io
        print(io, "FROM ", reader, "\n", "SELECT *")
        if !isnothing(filename)
            print(io, ", parse_filename(\"filename\", true) AS ", to_sql(Symbol(filename)))
        end
        if !isnothing(row_number)
            print(io, ", row_number() OVER (")
            isempty(order_by) || print(io, "ORDER BY ", join((to_sql(Symbol(c)) for c in order_by), ", "))
            print(io, ") AS ", to_sql(Symbol(row_number)))
        end
        print(io, ";")
    end

    return replace_table(repository, sql, table; schema, virtual)
end
