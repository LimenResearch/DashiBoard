using DuckDB, DuckDBUtils, DBInterface, Tables
using DuckDBUtils: to_sql
using FunSQL: From, Where, Get, Var, Select, Fun
using Test

@testset "show" begin
    r = Repository()
    @test sprint(show, r) == "Repository(DuckDB.DB(\":memory:\"), Connections(limit = 4096))"
    @test sprint(show, r.connections) == "Connections(limit = 4096)"

    r = Repository(limit = 100)
    @test sprint(show, r) == "Repository(DuckDB.DB(\":memory:\"), Connections(limit = 100))"

    mktempdir() do dir
        path = joinpath(dir, "test_db.duckdb")
        r = Repository(path, limit = 100)
        @test sprint(show, r) == "Repository(DuckDB.DB(\"$(path)\"), Connections(limit = 100))"
        DBInterface.close!(r)
    end
end

@testset "connections" begin
    r = Repository()
    con1 = acquire_connection(r)
    release_connection(r, con1)
    con2 = acquire_connection(r)
    @test con2 === con1
    release_connection(r, con2)
    drain_connections!(r)
    con3 = acquire_connection(r)
    @test con3 !== con1
    release_connection(r, con3)
    with_connection(r) do con
        @test con === con3
    end
    con4 = acquire_connection(r)
    @test con4 === con3
    release_connection(r, con4)
end

@testset "close" begin
    tryreadlink(path) = try
        readlink(path)
    catch
        nothing
    end

    mktempdir() do dir
        path = joinpath(dir, "closing.duckdb")
        r = Repository(path)
        DBInterface.execute(Returns(nothing), r, "CREATE TABLE t AS SELECT 1 AS x")
        drained = acquire_connection(r)
        release_connection(r, drained)
        drain_connections!(r)
        idle = acquire_connection(r)
        release_connection(r, idle)
        DBInterface.close!(r)
        # Every connection the repository opened is closed, whether idle or drained,
        # and so is the database: nothing holds the file any more.
        @test !isopen(idle) && !isopen(drained)
        @test !isopen(r.db)
        if Sys.islinux()
            held = filter(readdir("/proc/self/fd"; join = true)) do fd
                startswith(something(tryreadlink(fd), ""), path)
            end
            @test isempty(held)
        end
        # The file is intact and opens again.
        r = Repository(path)
        @test DBInterface.execute(Tables.columntable, r, "FROM t").x == [1]
        DBInterface.close!(r)
    end
end

@testset "acquisition_utils" begin
    s = Set([1, 3, 4, 7])
    idxs = DuckDBUtils.first_not_in!(s, 5)
    @test idxs == [2, 5, 6, 8, 9]
    @test issetequal(s, 1:9)
    s = Set([1, 3, 4, 7])
    idxs = DuckDBUtils.first_not_in!(s, 2)
    @test idxs == [2, 5]
    @test issetequal(s, [1, 2, 3, 4, 5, 7])
    s = Set([1, 3, 4, 7])
    @test_throws ArgumentError DuckDBUtils.first_not_in!(s, 4095)
end

@testset "utils" begin
    r = Repository()
    n = DBInterface.execute(
        DuckDBUtils.to_nrow,
        r,
        """
        CREATE TABLE t1 AS (SELECT 1 AS x, 2 AS j);
        """
    )
    @test n == 1

    res = DBInterface.execute(
        DuckDBUtils.table_creation_summary,
        r,
        """
        CREATE TABLE t2 AS (SELECT 1 AS x, 2 AS j);
        """
    )
    @test res == (; Count = 1)
end

@testset "catalog" begin
    catalog = DuckDBUtils.get_catalog()
    sql, ps = DuckDBUtils.render_params(catalog, Select("a" => Var.b), (b = 1,))
    @test sql == "SELECT \$1 AS \"a\""
    @test ps == [1]

    r = Repository()
    DuckDBUtils.query(Returns(nothing), r, "CREATE SCHEMA schm;")
    DuckDBUtils.query(
        Returns(nothing), r, """
        CREATE TABLE schm.tbl (i BIGINT);
        INSERT INTO schm.tbl VALUES (12);
        """
    )
    catalog = get_catalog(r; schema = "schm")
    @test haskey(catalog, "tbl")
    sql, ps = DuckDBUtils.render_params(catalog, From("tbl") |> Select("a" => Get.i, "b" => Var.c), (c = 2.2,))
    tbl = DBInterface.execute(Tables.columntable, r, sql, ps)
    @test tbl == (a = [12], b = [2.2])
end

@testset "macros" begin
    r = Repository()
    DuckDBUtils.query(Returns(nothing), r, "CREATE SCHEMA schm;")
    DuckDBUtils.query(
        Returns(nothing), r, """
        CREATE TABLE schm.tbl (i BIGINT, j BIGINT);
        INSERT INTO schm.tbl VALUES (12, 3);
        """
    )
    macros = [DuckDBUtils.SQLMacro("add1", ["x"], "x + 1"), DuckDBUtils.SQLMacro("multiply", ["x", "y"], "x * y")]

    query = From("tbl") |> Select("a" => Fun.add1(Get.i), "b" => Fun.multiply(Get.i, Get.j))
    tbl = DuckDBUtils.execute_with_macros(Tables.columntable, r, macros, query; schema = "schm")
    @test tbl == (a = [13], b = [36])
    # test that no functions were left in the repository
    s = DBInterface.execute(Tables.columntable, r, "FROM duckdb_functions() WHERE NOT internal;")
    @test isempty(Tables.rows(s))

    query = From("tbl") |> Select("a" => Fun.add1(Var.a), "b" => Fun.multiply(Get.i, Get.j))
    tbl = DuckDBUtils.execute_with_macros(Tables.columntable, r, macros, query, (a = 9,); schema = "schm")
    @test tbl == (a = [10], b = [36])
    # test that no functions were left in the repository
    s = DBInterface.execute(Tables.columntable, r, "FROM duckdb_functions() WHERE NOT internal;")
    @test isempty(Tables.rows(s))
end

@testset "load and delete tables" begin
    r = Repository()
    DBInterface.execute(Returns(nothing), r, "CREATE SCHEMA IF NOT EXISTS \"schm\";")

    x = (a = 1:3, b = ["a", "b", "c"])
    res = DuckDBUtils.load_table(r, x, "tbl"; schema = "schm")
    @test res == (; Count = 3)
    @test DuckDBUtils.colnames(r, "tbl"; schema = "schm") == ["a", "b"]

    tbl = DBInterface.execute(Tables.columntable, r, "FROM schm.tbl;")
    @test tbl.a == x.a
    @test tbl.b == x.b
    nm = DuckDBUtils.in_schema("tbl", "schm")
    tbl2 = DBInterface.execute(Tables.columntable, r, "FROM $(nm);")
    @test tbl2.a == x.a
    @test tbl2.b == x.b
    tbl3 = DBInterface.execute(Tables.columntable, r, From("tbl"); schema = "schm")
    @test tbl3.a == x.a
    @test tbl3.b == x.b

    tbl4 = DBInterface.execute(
        Tables.columntable,
        r,
        From("tbl") |> Where(Get.a .== Var.val),
        (val = 2,); schema = "schm"
    )
    @test tbl4.a == [2]
    @test tbl4.b == ["b"]

    @test_throws ArgumentError DuckDBUtils.replace_table(r, From("tbl"), [], "tbl2"; schema = "schm")

    res = DuckDBUtils.replace_table(r, From("tbl"), "tbl2"; schema = "schm", virtual = true)
    @test isnothing(res)
    tbl = DBInterface.execute(Tables.columntable, r, "FROM schm.tbl2;")
    @test tbl.a == x.a
    @test tbl.b == x.b
    DuckDBUtils.delete_table(r, "tbl2"; schema = "schm", virtual = true)

    mktempdir() do data_dir
        db_path = joinpath(data_dir, "db.duckdb")
        DBInterface.execute(Returns(nothing), r, "ATTACH '$(db_path)' AS my_db;")
        DBInterface.execute(Returns(nothing), r, "CREATE TABLE my_db.main.tbl(i BIGINT, j BIGINT);")
        res3 = DuckDBUtils.replace_table(r, "FROM my_db.tbl", "external_view"; schema = "schm", virtual = true)
        @test isnothing(res3)
        tbl = DBInterface.execute(Tables.columntable, r, "FROM schm.external_view;")
        @test tbl.i == Int64[]
        @test tbl.j == Int64[]
        DBInterface.execute(Returns(nothing), r, "DETACH my_db;")
    end

    res = DuckDBUtils.replace_table(r, From("tbl"), "tbl2"; schema = "schm")
    @test res == (; Count = 3)
    tbl = DBInterface.execute(Tables.columntable, r, "FROM schm.tbl2;")
    @test tbl.a == x.a
    @test tbl.b == x.b

    DuckDBUtils.delete_table(r, "tbl"; schema = "schm")
    @test_throws DuckDB.QueryException DBInterface.execute(Tables.columntable, r, "FROM schm.tbl;")

    DuckDBUtils.query(Returns(nothing), r, "CREATE SCHEMA schm2; CREATE TABLE schm2.tbl(i BIGINT);")
    ns = DBInterface.execute(res -> map(row -> row.table_name, res), r, "SELECT table_name FROM information_schema.tables WHERE table_schema = 'schm2';")
    @test ns == ["tbl"]
    @test_throws DuckDB.QueryException DuckDBUtils.transaction(r, "CREATE TABLE schm2.tbl;")
    DuckDBUtils.transaction(r, "CREATE TABLE schm2.tbl2(i BIGINT); CREATE TABLE schm2.tbl3(i BIGINT);")
    ns = DBInterface.execute(res -> map(row -> row.table_name, res), r, "SELECT table_name FROM information_schema.tables WHERE table_schema = 'schm2';")
    @test issetequal(ns, ["tbl", "tbl2", "tbl3"])
end

@testset "appender" begin
    r = Repository()
    schema = "schm"
    DuckDBUtils.query(Returns(nothing), r, "CREATE SCHEMA schm;")
    DuckDBUtils.initialize_table(r, ["col1", "col2"], [Int, String], "tbl"; schema)
    tbl = DBInterface.execute(Tables.columntable, r, "FROM schm.tbl")
    @test tbl == (col1 = Int[], col2 = String[])

    DuckDBUtils.with_appender(r, "tbl"; schema) do appender
        DuckDBUtils.append(appender, 1)
        DuckDBUtils.append(appender, "a")
        DuckDBUtils.end_row(appender)
        DuckDBUtils.append(appender, 2)
        DuckDBUtils.append(appender, "b")
        DuckDBUtils.end_row(appender)
    end

    tbl = DBInterface.execute(Tables.columntable, r, "FROM schm.tbl")
    @test tbl == (col1 = Int[1, 2], col2 = String["a", "b"])
end

@testset "table export" begin
    r = Repository()
    DBInterface.execute(Returns(nothing), r, "CREATE SCHEMA IF NOT EXISTS \"schm\";")

    mktempdir() do dir
        path1 = joinpath(dir, "table1.csv")
        path2 = joinpath(dir, "table2.csv")
        path3 = joinpath(dir, "table3.csv")
        x = (x = 1:3, y = ["a", "b", "c"])
        DuckDBUtils.with_table(r, x; schema = "schm") do name
            res1 = DuckDBUtils.export_table(r, From(name), path1; schema = "schm")
            res2 = DuckDBUtils.export_table(r, "FROM \"schm\".\"$(name)\"", path2)
            @test res1 == (; Count = 3)
            @test res2 == (; Count = 3)
            @test read(path1, String) == "x,y\n1,a\n2,b\n3,c\n"
            @test read(path2, String) == "x,y\n1,a\n2,b\n3,c\n"
            @test_warn "Schema will be ignored" DuckDBUtils.export_table(r, "FROM \"schm\".\"$(name)\"", path2; schema = "schm")
            # A string option reaches `COPY` quoted, so a tab delimiter is written as one.
            path4 = joinpath(dir, "table4.tsv")
            DuckDBUtils.export_table(r, From(name), path4; schema = "schm", format = "csv", delimiter = "\t")
            @test read(path4, String) == "x\ty\n1\ta\n2\tb\n3\tc\n"
            @test DuckDBUtils.coltypes(r, name; schema = "schm") == [(name = "x", type = "BIGINT"), (name = "y", type = "VARCHAR")]
        end
        mktempdir() do data_dir
            db_path = joinpath(data_dir, "db.duckdb")
            DBInterface.execute(Returns(nothing), r, "ATTACH '$(db_path)' AS my_db;")
            DBInterface.execute(Returns(nothing), r, "CREATE TABLE my_db.main.tbl(i BIGINT, j BIGINT);")
            res3 = DuckDBUtils.export_table(r, "FROM my_db.tbl", path3)
            @test res3 == (; Count = 0)
            @test read(path3, String) == "i,j\n"
            DBInterface.execute(Returns(nothing), r, "DETACH my_db;")
        end
    end
end

@testset "batches" begin
    r = Repository()
    nrows = 1000
    batchsize = 32
    tbl = (x = rand(Int, nrows), y = rand(nrows))
    DuckDBUtils.load_table(r, tbl, "tbl")
    with_connection(r) do con
        result = DBInterface.execute(con, "FROM tbl", DuckDB.StreamResult)
        batches = Batches(result, batchsize, nrows)
        ps = Iterators.partition(1:nrows, batchsize)
        N = length(ps)
        @test length(batches) == N
        l = Any[]
        for (batch, idxs) in zip(batches, ps)
            @test batch[:x] == tbl.x[idxs]
            @test batch[:y] == tbl.y[idxs]
            push!(l, batch)
        end
        @test length(l) == N
        s = sprint(show, batches)
        T = typeof(Tables.partitions(result))
        expected = """
        Batches{$(T), (:x, :y), Tuple{Union{Missing, Int64}, Union{Missing, Float64}}}(batchsize = 32, nrows = 1000)
        """
        @test s == chomp(expected)
        DBInterface.close!(result)
    end
end

@testset "files" begin
    r = Repository()
    x = (a = [1, 2], b = ["a", missing])
    DuckDBUtils.query(
        Returns(nothing), r,
        """
        INSTALL arrow FROM community;
        LOAD arrow;
        """
    )
    full_name = ""
    DuckDBUtils.with_table_name(r, file_based = true) do name
        full_name = DuckDBUtils.get_scratch_file(name)
        DuckDBUtils.with_table(r, x) do tbl_name
            DBInterface.execute(Returns(nothing), r, "COPY $(to_sql(Symbol(tbl_name))) TO $(to_sql(full_name));")
            @test isfile(full_name)
            tbl = DBInterface.execute(Tables.columntable, r, "FROM read_arrow($(to_sql(full_name)));")
            @test isequal(tbl.a, [1, 2])
            @test isequal(tbl.b, ["a", missing])
        end
    end
    @test startswith(full_name, DuckDBUtils.get_scratch_space())
    @test !isfile(full_name)

    @test_throws "Invalid file" DuckDBUtils.get_scratch_file("..")
    @test_throws "already a directory" DuckDBUtils.get_scratch_file(".")
end
