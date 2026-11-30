const DEFAULT_READERS = Dict(
    "csv" => csv_reader,
    "tsv" => csv_reader,
    "txt" => csv_reader,
    "json" => json_reader,
    "parquet" => parquet_reader,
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

@deprecate(
    load_files(repository::Repository, d::AbstractDict, args...; kwargs...),
    load_files(repository::Repository, data_path.(d["files"]), args...; kwargs...),
    false
)

@deprecate(
    load_files(repository::Repository, s::AbstractString, d::AbstractDict, args...; kwargs...),
    load_files(repository::Repository, abspath.(s, d["files"]), args...; kwargs...),
    false
)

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
        kwargs...
    )

    # Note: we avoid parameters as otherwise we could not create views
    # due to https://github.com/duckdb/duckdb/issues/13069
    reader = DEFAULT_READERS[format](files; kwargs...)

    sql = sprint() do io
        print(io, "FROM ", reader, "\n", "SELECT *")
        if !isnothing(filename)
            print(io, ", parse_filename(\"filename\", true) AS ", to_sql(Symbol(filename)))
        end
        if !isnothing(row_number)
            print(io, ", row_number() OVER () AS ", to_sql(Symbol(row_number)))
        end
        print(io, ";")
    end

    return replace_table(repository, sql, table; schema, virtual)
end
