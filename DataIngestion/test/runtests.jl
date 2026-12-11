using DataIngestion
using IntervalSets, Dates
using DBInterface, DuckDBUtils, DataFrames, JSON
using FunSQL: From, Get, Select
using Base.ScopedValues: @with
using Downloads
using Test

@testset "load" begin
    repo = Repository()
    DBInterface.execute(Returns(nothing), repo, "CREATE SCHEMA csv")
    DBInterface.execute(Returns(nothing), repo, "CREATE SCHEMA json")
    DBInterface.execute(Returns(nothing), repo, "CREATE SCHEMA parquet")

    df1 = DataFrame(x = [1, 2, 3], y = ["a", "b", "c"])
    df2 = DataFrame(x = [4, 5, 6], y = ["d", "e", "f"])
    DuckDBUtils.load_table(repo, df1, "source1")
    DuckDBUtils.load_table(repo, df2, "source2")

    mktempdir() do dir
        path1 = joinpath(dir, "test1")
        path2 = joinpath(dir, "test2")

        DBInterface.execute(Returns(nothing), repo, "COPY (FROM source1) TO '$path1.csv'")
        DBInterface.execute(Returns(nothing), repo, "COPY (FROM source1) TO '$path1.json'")
        DBInterface.execute(Returns(nothing), repo, "COPY (FROM source1) TO '$path1.parquet'")

        DBInterface.execute(Returns(nothing), repo, "COPY (FROM source2) TO '$path2.csv'")
        DBInterface.execute(Returns(nothing), repo, "COPY (FROM source2) TO '$path2.json'")
        DBInterface.execute(Returns(nothing), repo, "COPY (FROM source2) TO '$path2.parquet'")

        DataIngestion.load_files(repo, ["$path1.csv"], "custom_view"; schema = "csv", virtual = true)
        df′ = DBInterface.execute(DataFrame, repo, "FROM csv.custom_view")
        @test df′.x == [1, 2, 3]
        @test df′.y == ["a", "b", "c"]
        @test propertynames(df′) == [:x, :y]
        vs = DBInterface.execute(
            DataFrame,
            repo,
            "FROM duckdb_views() WHERE schema_name = 'csv' AND view_name = 'custom_view';"
        )
        @test nrow(vs) == 1

        DataIngestion.load_files(repo, ["$path1.csv"], "custom_table"; schema = "csv")
        df′ = DBInterface.execute(DataFrame, repo, "FROM csv.custom_table")
        @test df′.x == [1, 2, 3]
        @test df′.y == ["a", "b", "c"]
        @test propertynames(df′) == [:x, :y]
        ts = DBInterface.execute(
            DataFrame,
            repo,
            "FROM duckdb_tables() WHERE schema_name = 'csv' AND table_name = 'custom_table';"
        )
        @test nrow(ts) == 1

        DataIngestion.load_files(repo, ["$path1.csv"]; schema = "csv")
        df′ = DBInterface.execute(DataFrame, repo, "FROM csv.source")
        @test df′.x == [1, 2, 3]
        @test df′.y == ["a", "b", "c"]

        DataIngestion.load_files(repo, ["$path1.csv", "$path2.csv"]; schema = "csv", filename = "_name")
        df′ = DBInterface.execute(DataFrame, repo, "FROM csv.source")
        @test df′.x == [1, 2, 3, 4, 5, 6]
        @test df′.y == ["a", "b", "c", "d", "e", "f"]
        @test df′._name == ["test1", "test1", "test1", "test2", "test2", "test2"]

        # Any relation loads as files do; its columns are checked before anything is written.
        values = "(VALUES (3, 'c'), (1, 'a'), (2, 'b')) t(x, y)"
        @test DataIngestion.relation_columns(repo, values) == ["x", "y"]
        DataIngestion.load_relation(repo, values, "rel"; schema = "csv", row_number = "_id", order_by = ["x"])
        df′ = DBInterface.execute(DataFrame, repo, "FROM csv.rel ORDER BY _id")
        @test (df′.x, df′.y) == ([1, 2, 3], ["a", "b", "c"])
        reserved = try DataIngestion.load_relation(repo, values, "rel"; schema = "csv", row_number = "x") catch e; e end
        @test reserved isa DataIngestion.ColumnError && (reserved.reason, reserved.columns) == ("reserved", ["x"])
        absent = try DataIngestion.load_relation(repo, values, "rel"; schema = "csv", row_number = "_id", order_by = ["y", "z"]) catch e; e end
        @test absent isa DataIngestion.ColumnError && (absent.reason, absent.columns) == ("missing", ["z"])
        @test_throws DataIngestion.ColumnError DataIngestion.load_files(repo, ["$path1.csv"]; schema = "csv", row_number = "y")

        # Read as 4, 5, 6, 1, 2, 3 but numbered in the order of `x`.
        DataIngestion.load_files(repo, ["$path2.csv", "$path1.csv"]; schema = "csv", row_number = "_id", order_by = ["x"])
        df′ = DBInterface.execute(DataFrame, repo, "FROM csv.source ORDER BY x")
        @test df′._id == 1:6
        @test_throws ArgumentError DataIngestion.load_files(repo, ["$path1.csv"]; schema = "csv", order_by = ["x"])

        DataIngestion.load_files(repo, ["$path1.json"]; schema = "json")
        df′ = DBInterface.execute(DataFrame, repo, "FROM json.source")
        @test df′.x == [1, 2, 3]
        @test df′.y == ["a", "b", "c"]

        DataIngestion.load_files(repo, ["$path1.json", "$path2.json"]; schema = "json", filename = "filename")
        df′ = DBInterface.execute(DataFrame, repo, "FROM json.source")
        @test df′.x == [1, 2, 3, 4, 5, 6]
        @test df′.y == ["a", "b", "c", "d", "e", "f"]
        @test df′.filename == ["test1", "test1", "test1", "test2", "test2", "test2"]

        DataIngestion.load_files(repo, ["$path1.parquet"]; schema = "parquet", filename = "filename")
        df′ = DBInterface.execute(DataFrame, repo, "FROM parquet.source")
        @test df′.x == [1, 2, 3]
        @test df′.y == ["a", "b", "c"]
        @test df′.filename == ["test1", "test1", "test1"]

        DataIngestion.load_files(repo, ["$path1.parquet", "$path2.parquet"]; schema = "parquet", filename = "filename")
        df′ = DBInterface.execute(DataFrame, repo, "FROM parquet.source")
        @test df′.x == [1, 2, 3, 4, 5, 6]
        @test df′.y == ["a", "b", "c", "d", "e", "f"]
        @test df′.filename == ["test1", "test1", "test1", "test2", "test2", "test2"]

        acceptable_paths = @with DataIngestion.DATA_DIR => dir DataIngestion.acceptable_paths()
        @test issetequal(
            acceptable_paths,
            ["test1.csv", "test1.json", "test1.parquet", "test2.csv", "test2.json", "test2.parquet"]
        )
    end
end

@testset "filtering" begin
    repo = Repository()
    schema = "schm"
    DBInterface.execute(Returns(nothing), repo, "CREATE SCHEMA schm")
    mktempdir() do data_dir
        Downloads.download(
            "https://raw.githubusercontent.com/jbrownlee/Datasets/master/pollution.csv",
            joinpath(data_dir, "pollution.csv")
        )
        DataIngestion.load_files(repo, [abspath(data_dir, "pollution.csv")], "custom_table")
        DataIngestion.load_files(repo, [abspath(data_dir, "pollution.csv")]; schema)
    end

    f1 = DataIngestion.IntervalFilter(
        "hour",
        1 .. 3
    )

    f2 = DataIngestion.ListFilter(
        "cbwd",
        ["NW", "SE"]
    )

    f3 = DataIngestion.IntervalFilter(
        "day",
        1 .. 15
    )

    filters = [f1, f2, f3]

    DataIngestion.select(repo, filters, "custom_table" => "custom_selection")
    DataIngestion.select(repo, filters; schema)
    DataIngestion.select(
        repo, filters, From("custom_table") => "slim_selection";
        transform = Select(Get.hour)
    )

    df = DBInterface.execute(DataFrame, repo, "FROM custom_selection")
    @test issetequal(df.cbwd, ["NW", "SE"])
    @test issetequal(df.hour, 1:3)
    @test issetequal(df.day, 1:15)

    df = DBInterface.execute(DataFrame, repo, "FROM schm.selection")
    @test issetequal(df.cbwd, ["NW", "SE"])
    @test issetequal(df.hour, 1:3)
    @test issetequal(df.day, 1:15)

    df = DBInterface.execute(DataFrame, repo, "FROM slim_selection")
    @test issetequal(df.hour, 1:3)
    @test names(df) == ["hour"]

    DataIngestion.select(repo, []; schema)
    df = DBInterface.execute(DataFrame, repo, "FROM schm.selection")
    orig = DBInterface.execute(DataFrame, repo, "FROM schm.source")
    @test nrow(df) == nrow(orig)

    # empty list filter
    filters = [DataIngestion.ListFilter("cbwd", [])]
    DataIngestion.select(repo, filters, "custom_table" => "empty_selection")
    df = DBInterface.execute(DataFrame, repo, "FROM empty_selection")
    @test nrow(df) == 0

    # error with missings
    @test_throws ArgumentError DataIngestion.ListFilter("cbwd", [missing, "SE"])
end

@testset "dates" begin
    repo = Repository()
    schema = "schm"
    DBInterface.execute(Returns(nothing), repo, "CREATE SCHEMA schm")
    path = joinpath(@__DIR__, "static", "dates.csv")
    DataIngestion.load_files(repo, [path]; dateformat = "%m/%d/%Y", schema)
    f = IntervalFilter("date", Date(2023, 12, 09) .. Date(2023, 12, 10))
    DataIngestion.select(repo, [f]; schema)
    df = DBInterface.execute(DataFrame, repo, "FROM schm.selection")
    df′ = DataFrame(
        row = [1, 2],
        date = [Date(2023, 12, 09), Date(2023, 12, 10)],
        time = [Time(15, 25, 0), Time(14, 22, 0)]
    )
    @test df.row == df′.row
    @test df.date == df′.date
    @test df.time == df′.time
end

@testset "from json" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "filters.json"))
    filters = DataIngestion.Filter.(d)

    @test length(filters) == 2
    @test filters[1] isa DataIngestion.IntervalFilter
    @test filters[1].colname == "year"
    @test filters[1].interval == DataIngestion.Interval(2011, 2012)

    @test filters[2] isa DataIngestion.ListFilter
    @test filters[2].colname == "cbwd"
    @test filters[2].list == ["NW", "SE"]
end

@testset "summary" begin
    repo = Repository()
    schema = "schm"
    DBInterface.execute(Returns(nothing), repo, "CREATE SCHEMA schm")
    mktempdir() do data_dir
        Downloads.download(
            "https://raw.githubusercontent.com/jbrownlee/Datasets/master/pollution.csv",
            joinpath(data_dir, "pollution.csv")
        )
        DataIngestion.load_files(repo, [abspath(data_dir, "pollution.csv")]; schema)
    end
    info = DataIngestion.summarize(repo, "source"; schema)
    df = DBInterface.execute(DataFrame, repo, "FROM schm.source")
    @test [x.name for x in info] == names(df)

    No_min, No_max = extrema(df.No)
    @test info[1].name == "No"
    @test info[1].type == "numerical"
    @test info[1].eltype == "int"
    @test info[1].summary == (min = No_min, max = No_max)

    @test info[10].name == "cbwd"
    @test info[10].type == "categorical"
    @test info[10].eltype == "string"
    @test info[10].summary == unique(sort(df.cbwd))

    Iws_min, Iws_max = extrema(df.Iws)
    @test info[11].name == "Iws"
    @test info[11].type == "numerical"
    @test info[11].eltype == "float"
    @test info[11].summary == (min = Iws_min, max = Iws_max)
end
