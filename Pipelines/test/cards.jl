repo = Repository()

mktempdir() do dir
    Downloads.download(
        "https://raw.githubusercontent.com/jbrownlee/Datasets/master/pollution.csv",
        joinpath(dir, "pollution.csv")
    )
    DataIngestion.load_files(repo, [abspath(dir, "pollution.csv")])
end

filters = DataIngestion.Filter.([])
DataIngestion.select(repo, filters)

# The report as the server asks for it, through JSON because that is how a client reads it.
function run_report(node, table)
    return JSON.parse(JSON.json(only(Pipelines.report(repo, [node], table, "No"))))
end

@testset "split" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "split.json"))
    card = Pipelines.Card(d["tiles"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["No", "cbwd"]
    @test Pipelines.get_node_outputs(node) == ["_tiled_partition"]

    Pipelines.train_evaljoin!(repo, node, "selection" => "split", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM split")
    @test count(==(1), df._tiled_partition) == 29218
    @test count(==(2), df._tiled_partition) == 14606
    report = run_report(node, "split")
    @test report["type"] == "split"
    @test isempty(report["training"])
    @test report["evaluation"] == Dict("training_rows" => 29218, "validation_rows" => 14606)
    @test isempty(report["error"])

    # a report that cannot be computed says so instead of throwing
    report = @test_logs (:error,) run_report(node, "selection")
    @test isempty(report["evaluation"])
    @test occursin("_tiled_partition", report["error"]["message"])

    # test repeating strategy
    card = Pipelines.Card(d["tiles2"])
    str, _ = DuckDBUtils.render_params(
        DuckDBUtils.get_catalog(repo),
        Partition() |> Select(card.output => Pipelines.get_sql(card.method))
    )
    @test str == "SELECT list_extract(list_value(1, 1, 2), \
        ((((ntile(7) OVER ()) - 1) % 3) + 1)) AS \"_tiled_partition\""
    node = Node(card)

    Pipelines.train_evaljoin!(repo, node, "selection" => "split", "No")
    v1 = DBInterface.execute(DataFrame, repo, "FROM split")._tiled_partition

    card = Pipelines.Card(d["tiles3"])
    str, _ = DuckDBUtils.render_params(
        DuckDBUtils.get_catalog(repo),
        Partition() |> Select(card.output => Pipelines.get_sql(card.method))
    )
    @test str == "SELECT list_extract(list_value(1, 1, 2, 1, 1, 2, 1), \
        ((((ntile(7) OVER ()) - 1) % 7) + 1)) AS \"_tiled_partition\""
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "split", "No")
    v2 = DBInterface.execute(DataFrame, repo, "FROM split")._tiled_partition
    @test v1 == v2

    # TODO: test by group as well

    card = Pipelines.Card(d["percentile"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "split", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM split")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "_percentile_partition",
    ]
    @test count(==(1), df._percentile_partition) == 39441
    @test count(==(2), df._percentile_partition) == 4383
    # TODO: port TimeFunnelUtils tests
end

@testset "widow_function" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "window_function.json"))
    card = Pipelines.Card(d["row_number"])
    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["No", "cbwd"]
    @test Pipelines.get_node_outputs(node) == ["_row_number"]

    Pipelines.train_evaljoin!(repo, node, "selection" => "output", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM output")
    for dd in groupby(df, :cbwd)
        sorted = sort(dd, :No)
        @test sorted._row_number == axes(sorted.No, 1)
    end

    card = Pipelines.Card(d["percent_rank"])
    node = Node(card)

    Pipelines.train_evaljoin!(repo, node, "selection" => "output", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM output")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "_percent_rank",
    ]
    for dd in groupby(df, :cbwd)
        sorted = sort(dd, :No)
        @test sorted._percent_rank ≈ (denserank(sorted.No) .- 1) ./ (length(sorted.No) - 1)
    end

    card = Pipelines.Card(d["rank"])
    node = Node(card)

    Pipelines.train_evaljoin!(repo, node, "selection" => "output", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM output")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "_rank",
    ]
    for dd in groupby(df, :cbwd)
        sorted = sort(dd, :No)
        @test sorted._rank == denserank(sorted.No)
    end
end

# TODO: also test partitioned version
@testset "rescale" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "rescale.json"))

    card = Pipelines.Card(d["zscore"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["cbwd", "TEMP"]
    @test Pipelines.get_node_outputs(node) == ["TEMP_rescaled"]

    Pipelines.train_evaljoin!(repo, node, "selection" => "rescaled", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM rescaled")

    aux = transform(
        groupby(df, "cbwd"),
        "TEMP" => mean => "TEMP_mean",
        "TEMP" => (x -> std(x, corrected = false)) => "TEMP_std"
    )
    @test aux.TEMP_rescaled ≈ @. (aux.TEMP - aux.TEMP_mean) / aux.TEMP_std
    training = run_report(node, "rescaled")["training"]
    @test training["method"] == "zscore"
    @test length(training["statistics"]) == length(unique(df.cbwd))
    for entry in training["statistics"]
        row = first(eachrow(aux[aux.cbwd .== entry["group"]["cbwd"], :]))
        @test entry["column"] == "TEMP"
        @test entry["mean"] ≈ row.TEMP_mean
        @test entry["std"] ≈ row.TEMP_std
    end

    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE tbl AS
        SELECT No, cbwd, TEMP_rescaled FROM rescaled;
        """
    )
    Pipelines.evaljoin(repo, invert(node), "tbl" => "inverted", "No")
    df′ = DBInterface.execute(DataFrame, repo, "FROM inverted")
    @test df′.TEMP ≈ df.TEMP

    card = Pipelines.Card(d["zscore2"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "rescaled", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM rescaled")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "TEMP_rescaled", "PRES_rescaled",
    ]

    TEMP_mean, TEMP_std = mean(df.TEMP), std(df.TEMP, corrected = false)
    PRES_mean, PRES_std = mean(df.PRES), std(df.PRES, corrected = false)

    @test df.TEMP_rescaled ≈ @. (df.TEMP - TEMP_mean) / TEMP_std
    @test df.PRES_rescaled ≈ @. (df.PRES - PRES_mean) / PRES_std
    DBInterface.execute(
        Returns(nothing),
        repo,
        # Simulate that we have a `PRES_hat_rescaled` column to denormalize
        """
        CREATE OR REPLACE TABLE tbl AS
        SELECT No, TEMP_rescaled AS PRES_rescaled_hat FROM rescaled;
        """
    )

    Pipelines.evaljoin(repo, invert(node), "tbl" => "inverted", "No")
    df′ = DBInterface.execute(DataFrame, repo, "FROM inverted")
    @test df′.PRES_hat ≈ @. PRES_mean + df.TEMP_rescaled * PRES_std

    card = Pipelines.Card(d["maxabs"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "rescaled", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM rescaled")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "TEMP_rescaled",
    ]

    aux = transform(
        groupby(df, ["year", "month", "cbwd"]),
        "TEMP" => (x -> maximum(abs, x)) => "TEMP_maxabs"
    )
    @test aux.TEMP_rescaled ≈ @. aux.TEMP / aux.TEMP_maxabs

    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE tbl AS
        SELECT No, year, month, cbwd, TEMP_rescaled FROM rescaled;
        """
    )
    Pipelines.evaljoin(repo, invert(node), "tbl" => "inverted", "No")
    df′ = DBInterface.execute(DataFrame, repo, "FROM inverted")
    @test df′.TEMP ≈ df.TEMP

    card = Pipelines.Card(d["minmax"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "rescaled", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM rescaled")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "TEMP_rescaled",
    ]
    min, max = extrema(df.TEMP)
    @test df.TEMP_rescaled ≈ @. (df.TEMP - min) / (max - min)

    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE tbl AS
        SELECT No, TEMP_rescaled FROM rescaled;
        """
    )
    Pipelines.evaljoin(repo, invert(node), "tbl" => "inverted", "No")
    df′ = DBInterface.execute(DataFrame, repo, "FROM inverted")
    @test df′.TEMP ≈ df.TEMP

    card = Pipelines.Card(d["log"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "rescaled", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM rescaled")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "PRES_rescaled",
    ]
    @test df.PRES_rescaled ≈ @. log(df.PRES)

    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE tbl AS
        SELECT No, PRES_rescaled FROM rescaled;
        """
    )
    Pipelines.evaljoin(repo, invert(node), "tbl" => "inverted", "No")
    df′ = DBInterface.execute(DataFrame, repo, "FROM inverted")
    @test df′.PRES ≈ df.PRES

    card = Pipelines.Card(d["logistic"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "rescaled", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM rescaled")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "hour_rescaled",
    ]
    @test df.hour_rescaled ≈ @. 1 / (1 + exp(- df.hour))

    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE tbl AS
        SELECT No, hour_rescaled FROM rescaled;
        """
    )
    Pipelines.evaljoin(repo, invert(node), "tbl" => "inverted", "No")
    df′ = DBInterface.execute(DataFrame, repo, "FROM inverted")
    @test df′.hour ≈ df.hour
end

@testset "cluster" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "cluster.json"))

    card = Pipelines.Card(d["kmeans"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["TEMP", "PRES", "Iws"]
    @test Pipelines.get_node_outputs(node) == ["cluster"]

    Pipelines.train_evaljoin!(repo, node, "selection" => "clustering", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM clustering")

    train_df = DBInterface.execute(DataFrame, repo, "FROM selection")
    rng = StreamlinerCore.get_rng(1234)
    weights = train_df.Iws
    R = kmeans([train_df.TEMP train_df.PRES train_df.Iws]', 3; maxiter = 100, tol = 1.0e-6, rng, weights)
    @test assignments(R) == df.cluster
    training = run_report(node, "clustering")["training"]
    @test training["n_clusters"] == 3
    @test training["noise_rows"] == 0
    for entry in training["clusters"]
        k = entry["cluster"]
        @test entry["rows"] == R.counts[k]
        @test [entry["center"][input] for input in card.inputs] ≈ R.centers[:, k]
    end
    # a model saved without the centers
    (; label, id) = get_model(node)
    old = Pipelines.report(repo, card, (; label, id))["training"]["clusters"]
    @test all(c -> !haskey(c, "center"), old)
    @test sum(c -> c["rows"], old) == nrow(df)

    # the configured dissimilarity reaches the fit
    card = Pipelines.Card(d["kmeansCityblock"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "clustering", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM clustering")
    train_df = DBInterface.execute(DataFrame, repo, "FROM selection")
    rng = StreamlinerCore.get_rng(1234)
    R = kmeans(
        [train_df.TEMP train_df.PRES]', 3;
        maxiter = 100, tol = 1.0e-6, rng, distance = Pipelines.Cityblock(),
    )
    @test assignments(R) == df.cbcluster

    card = Pipelines.Card(d["dbscan"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["TEMP", "PRES"]
    @test Pipelines.get_node_outputs(node) == ["dbcluster"]

    Pipelines.train_evaljoin!(repo, node, "selection" => "clustering", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM clustering")

    train_df = DBInterface.execute(DataFrame, repo, "FROM selection")
    R = dbscan([train_df.TEMP train_df.PRES]', 0.02)
    @test assignments(R) == df.dbcluster
    training = run_report(node, "clustering")["training"]
    @test [c["rows"] for c in training["clusters"]] == R.counts
    @test training["noise_rows"] == count(==(0), df.dbcluster)

    # the configured metric reaches the dbscan fit
    card = Pipelines.Card(d["dbscanCityblock"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "selection" => "clustering", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM clustering")
    train_df = DBInterface.execute(DataFrame, repo, "FROM selection")
    R = dbscan([train_df.TEMP train_df.PRES]', 0.02; metric = Pipelines.Cityblock())
    @test assignments(R) == df.dbcbcluster

    # affinity propagation builds a dense N×N similarity matrix: test on a
    # small table, deduplicated so that the fit converges (identical points
    # receive identical messages and can keep oscillating)
    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE cl_small AS (
            SELECT min("No") AS "No", "TEMP", "PRES"
            FROM (FROM selection LIMIT 200)
            GROUP BY "TEMP", "PRES"
            ORDER BY "No"
        );
        """
    )
    card = Pipelines.Card(d["affinity"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["TEMP", "PRES"]
    @test Pipelines.get_node_outputs(node) == ["apcluster"]

    Pipelines.train_evaljoin!(repo, node, "cl_small" => "clustering", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM clustering")

    train_df = DBInterface.execute(DataFrame, repo, "FROM cl_small")
    X = [train_df.TEMP train_df.PRES]'
    S = -Pipelines.pairwise(Pipelines.SqEuclidean(), X, dims = 2)
    S[Pipelines.diagind(S)] .= vec(median(S, dims = 1))
    R = affinityprop(S; maxiter = 200, tol = 1.0e-6, damp = 0.5)
    @test R.converged
    @test df.apcluster == assignments(R)
    training = run_report(node, "clustering")["training"]
    @test [c["exemplar"] for c in training["clusters"]] == train_df.No[R.exemplars]

    # a non-Minkowski metric has no KDTree path, so the fit materializes a dense N×N
    # distance matrix: test on a slice small enough to hold one
    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE cl_slice AS (
            SELECT * FROM selection ORDER BY "No" LIMIT 2000
        );
        """
    )
    card = Pipelines.Card(d["nonMinkowski"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "cl_slice" => "clustering", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM clustering")
    train_df = DBInterface.execute(DataFrame, repo, "FROM cl_slice")
    X = [train_df.TEMP train_df.PRES]'
    R = dbscan(
        Pipelines.pairwise(Pipelines.RMSDeviation(), X, dims = 2), 1.2;
        metric = nothing,
    )
    @test assignments(R) == df.non_minkowski
    # the configured metric is load-bearing: at this radius Euclidean partitions differently
    @test assignments(dbscan(X, 1.2)) != df.non_minkowski
end

@testset "dimensionality reduction" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "dimensionality_reduction.json"))

    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE small AS (
            FROM selection
            LIMIT 100
        );
        """
    )
    part_card = Pipelines.Card(d["partition"])
    part_node = Node(part_card)
    Pipelines.train_evaljoin!(repo, part_node, "small" => "partition", "No")

    card = Pipelines.Card(d["pca"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["DEWP", "TEMP", "PRES", "partition"]
    @test Pipelines.get_node_outputs(node) == ["component_1", "component_2"]

    Pipelines.train_evaljoin!(repo, node, "partition" => "dimres", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM dimres")

    train_df = DBInterface.execute(DataFrame, repo, "FROM partition WHERE partition = 1")
    model = fit(PCA, [train_df.DEWP train_df.TEMP train_df.PRES]', maxoutdim = 2)
    X = [df.DEWP df.TEMP df.PRES]'
    Y = predict(model, X)
    @test Y[1, :] == df.component_1
    @test Y[2, :] == df.component_2
    training = run_report(node, "dimres")["training"]
    @test training["n_components"] == 2
    @test training["explained_variance_ratio"] ≈ principalvars(model) ./ var(model)
    @test training["loadings"]["TEMP"] ≈ loadings(model)[2, :]

    card = Pipelines.Card(d["ppca"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["DEWP", "TEMP", "PRES", "partition"]
    @test Pipelines.get_node_outputs(node) == ["component_1", "component_2"]

    Pipelines.train_evaljoin!(repo, node, "partition" => "dimres", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM dimres")

    train_df = DBInterface.execute(DataFrame, repo, "FROM partition WHERE partition = 1")
    model = fit(
        PPCA,
        [train_df.DEWP train_df.TEMP train_df.PRES]',
        maxoutdim = 2,
        tol = 1.0e-5,
        maxiter = 100
    )
    X = [df.DEWP df.TEMP df.PRES]'
    Y = predict(model, X)
    @test Y[1, :] == df.component_1
    @test Y[2, :] == df.component_2
    training = run_report(node, "dimres")["training"]
    @test issetequal(keys(training), ["n_components", "loadings"])

    card = Pipelines.Card(d["factoranalysis"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["DEWP", "TEMP", "PRES", "partition"]
    @test Pipelines.get_node_outputs(node) == ["component_1", "component_2"]

    Pipelines.train_evaljoin!(repo, node, "partition" => "dimres", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM dimres")

    train_df = DBInterface.execute(DataFrame, repo, "FROM partition WHERE partition = 1")
    model = fit(
        FactorAnalysis,
        [train_df.DEWP train_df.TEMP train_df.PRES]',
        maxoutdim = 2,
        tol = 1.0e-5,
        maxiter = 100
    )
    X = [df.DEWP df.TEMP df.PRES]'
    Y = predict(model, X)
    @test Y[1, :] == df.component_1
    @test Y[2, :] == df.component_2

    card = Pipelines.Card(d["mds"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["DEWP", "TEMP", "PRES", "partition"]
    @test Pipelines.get_node_outputs(node) == ["component_1", "component_2"]

    Pipelines.train_evaljoin!(repo, node, "partition" => "dimres", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM dimres")

    train_df = DBInterface.execute(DataFrame, repo, "FROM partition WHERE partition = 1")
    model = fit(
        MDS,
        [train_df.DEWP train_df.TEMP train_df.PRES]',
        maxoutdim = 2,
        distances = false
    )
    X = [df.DEWP df.TEMP df.PRES]'
    Y = stack(x -> vec(predict(model, x)), eachcol(X))
    @test Y[1, :] == df.component_1
    @test Y[2, :] == df.component_2
    @test run_report(node, "dimres")["training"] == Dict("n_components" => 2)
end

@testset "anomaly" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "anomaly.json"))

    DBInterface.execute(
        Returns(nothing),
        repo,
        """
        CREATE OR REPLACE TABLE small AS (
            FROM selection
            LIMIT 300
        );
        """
    )
    part_node = Node(Pipelines.Card(d["partition"]))
    Pipelines.train_evaljoin!(repo, part_node, "small" => "partition", "No")
    train_df = DBInterface.execute(DataFrame, repo, "FROM partition WHERE partition = 1")
    X_train = Matrix{Float64}([train_df.DEWP train_df.TEMP train_df.PRES]')

    for (key, output) in ["isolation_forest" => "anomaly_score", "mahalanobis" => "distance",
                          "pca_reconstruction" => "anomaly_score"]
        card = Pipelines.Card(d[key])
        node = Node(card)
        @test Pipelines.get_node_inputs(node) == ["DEWP", "TEMP", "PRES", "partition"]
        @test Pipelines.get_node_outputs(node) == [output]

        Pipelines.train_evaljoin!(repo, node, "partition" => "anomaly", "No")
        df = DBInterface.execute(DataFrame, repo, "FROM anomaly ORDER BY No")
        # every row is scored, inside the training partition and outside it
        @test nrow(df) == 300
        @test all(isfinite, df[!, output])
        @test all(≥(0), df[!, output])

        # the card scores with the detector fitted on the training rows only
        detector = card.method(X_train)
        X = Matrix{Float64}([df.DEWP df.TEMP df.PRES]')
        @test Pipelines.anomaly_score(detector, X) ≈ df[!, output]

        evaluation = run_report(node, "anomaly")["evaluation"]
        @test evaluation["rows"] == 300
        @test evaluation["max"] ≈ maximum(df[!, output])
        @test evaluation["mean"] ≈ mean(df[!, output])
        @test evaluation["quantiles"]["0.95"] ≈ quantile(df[!, output], 0.95)
    end

    # a seeded forest is reproducible
    card = Pipelines.Card(d["isolation_forest"])
    s1 = Pipelines.anomaly_score(card.method(X_train), X_train)
    s2 = Pipelines.anomaly_score(card.method(X_train), X_train)
    @test s1 == s2
    @test all(s -> 0 < s < 1, s1)
end

@testset "anomaly detectors find planted outliers" begin
    rng = Pipelines.get_rng(7)
    # 500 normal rows on a correlated plane, plus 5 rows off it and 5 rows far from the cloud
    N = 500
    a, b = randn(rng, N), randn(rng, N)
    X = vcat(a', b', (a .+ b .+ 0.05 .* randn(rng, N))')
    off_plane = vcat(randn(rng, 5)', randn(rng, 5)', (3 .* ones(5))')
    far = 8 .* ones(3, 5)
    X_all = hcat(X, off_plane, far)
    planted = N+1:N+10

    for method in [
            Pipelines.IsolationForestMethod(trees = 200, seed = 3),
            Pipelines.MahalanobisMethod(),
            Pipelines.PCAReconstructionMethod(n_components = 2),
        ]
        detector = method(X)
        scores = Pipelines.anomaly_score(detector, X_all)
        top = partialsortperm(scores, 1:10, rev = true)
        # the far rows are caught by every detector
        @test issubset(N+6:N+10, top)
        if !(method isa Pipelines.IsolationForestMethod)
            # rows that break the correlation are caught by the covariance-aware detectors
            @test issetequal(top, planted)
        end
    end

    @test Pipelines.average_path_length(1) == 0
    @test Pipelines.average_path_length(2) == 1
end

@testset "glm" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "glm.json"))

    part_card = Pipelines.Card(d["partition"])
    part_node = Node(part_card)
    Pipelines.train_evaljoin!(repo, part_node, "selection" => "partition", "No")

    card = Pipelines.Card(d["hasPartition"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["cbwd", "year", "No", "TEMP", "partition"]
    @test Pipelines.get_node_outputs(node) == ["TEMP_hat"]

    Pipelines.train_evaljoin!(repo, node, "partition" => "glm", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM glm")
    train_df = DBInterface.execute(DataFrame, repo, "FROM partition WHERE partition = 1")
    m = lm(@formula(TEMP ~ 1 + cbwd * year + No), train_df)
    @test predict(m, df) == df.TEMP_hat
    training = run_report(node, "glm")["training"]
    @test [c["name"] for c in training["coefficients"]] == coefnames(m)
    @test [c["estimate"] for c in training["coefficients"]] ≈ coef(m)
    @test training["nobs"] == nrow(train_df)
    @test training["r2"] ≈ r2(m)

    # collinear terms leave a coefficient with no standard error, which JSON cannot write as `NaN`
    collinear = (; x = [1.0, 2.0, 3.0, 4.0], x2 = [2.0, 4.0, 6.0, 8.0], y = [1.0, 3.0, 2.0, 5.0])
    fitted = Pipelines.fit_report(lm(@formula(y ~ 1 + x + x2), collinear))
    @test any(c -> isnothing(c["std_error"]), fitted["coefficients"])
    @test JSON.json(fitted) isa String

    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "glm.json"))

    card = Pipelines.Card(d["hasWeights"])

    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "partition" => "glm", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM glm")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "partition", "PRES_hat",
    ]
    train_df = DBInterface.execute(DataFrame, repo, "FROM partition")
    weights = fweights(train_df.Iws)
    m = glm(@formula(PRES ~ 1 + cbwd * year + No), train_df, Gamma(); weights)
    @test predict(m, df) == df.PRES_hat
    training = run_report(node, "glm")["training"]
    @test training["deviance"] ≈ deviance(m)
    @test !haskey(training, "r2")

    card = Pipelines.Card(d["isMixed"])

    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "partition" => "mixed_model", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM mixed_model")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "partition", "TEMP_hat",
    ]
    train_df = DBInterface.execute(DataFrame, repo, "FROM partition")
    m = lmm(@formula(TEMP ~ 1 + year + (1 | cbwd)), train_df)
    @test predict(m, df) == df.TEMP_hat
    training = run_report(node, "mixed_model")["training"]
    @test [c["estimate"] for c in training["coefficients"]] ≈ coef(m)
    @test training["n_groups"] == length(unique(train_df.cbwd))
    @test only(training["random_effects"])["name"] == "(Intercept)"
    @test only(training["random_effects"])["variance"] ≈ only(only(m.σs))^2
    @test training["residual_variance"] ≈ MixedModels.varest(m)

    card = Pipelines.Card(d["isMixedHasWeights"])

    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "partition" => "mixed_model", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM mixed_model")
    @test names(df) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP",
        "PRES", "cbwd", "Iws", "Is", "Ir", "partition", "TEMP_hat",
    ]
    train_df = DBInterface.execute(DataFrame, repo, "FROM partition")
    weights = train_df.Iws
    m = lmm(@formula(TEMP ~ 1 + year + (1 | cbwd)), train_df; weights)
    @test predict(m, df) == df.TEMP_hat
end

@testset "interp" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "interp.json"))

    part_card = Pipelines.Card(d["partition"])
    part_node = Node(part_card)
    Pipelines.train_evaljoin!(repo, part_node, "selection" => "partition", "No")

    card = Pipelines.Card(d["constant"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["No", "TEMP", "PRES", "partition"]
    @test Pipelines.get_node_outputs(node) == ["TEMP_hat", "PRES_hat"]

    Pipelines.train_evaljoin!(repo, node, "partition" => "interp", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM interp ORDER BY No")
    train_df = DBInterface.execute(DataFrame, repo, "FROM partition WHERE partition = 1 ORDER BY  No")
    ips = [
        ConstantInterpolation(
            train_df.TEMP,
            train_df.No,
            extrapolation_left = ExtrapolationType.Extension,
            extrapolation_right = ExtrapolationType.Extension,
            dir = :right
        ),
        ConstantInterpolation(
            train_df.PRES,
            train_df.No,
            extrapolation_left = ExtrapolationType.Extension,
            extrapolation_right = ExtrapolationType.Extension,
            dir = :right
        ),
    ]

    @test ips[1](float.(df.No)) == df.TEMP_hat
    @test ips[2](float.(df.No)) == df.PRES_hat

    card = Pipelines.Card(d["quadratic"])

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["No", "TEMP", "PRES", "partition"]
    @test Pipelines.get_node_outputs(node) == ["TEMP_hat", "PRES_hat"]

    Pipelines.train_evaljoin!(repo, node, "partition" => "interp", "No")
    df = DBInterface.execute(DataFrame, repo, "FROM interp ORDER BY No")
    train_df = DBInterface.execute(DataFrame, repo, "FROM partition WHERE partition = 1 ORDER BY  No")
    ips = [
        QuadraticInterpolation(
            train_df.TEMP,
            train_df.No,
            extrapolation_left = ExtrapolationType.Linear,
            extrapolation_right = ExtrapolationType.Linear
        ),
        QuadraticInterpolation(
            train_df.PRES,
            train_df.No,
            extrapolation_left = ExtrapolationType.Linear,
            extrapolation_right = ExtrapolationType.Linear
        ),
    ]

    @test ips[1](float.(df.No)) == df.TEMP_hat
    @test ips[2](float.(df.No)) == df.PRES_hat
end

@testset "gaussian encoding" begin
    selection = DBInterface.execute(DataFrame, repo, "FROM selection")
    origin = transform(
        selection,
        [:year, :month, :day] => ByRow((y, m, d) -> Date(y, m, d)) => :date,
        :hour => ByRow(x -> Time(x, 0)) => :time
    )

    DuckDBUtils.load_table(repo, origin, "origin")

    @testset "GaussianEncodingCard construction" begin
        base_fields = Dict(
            "type" => "gaussian_encoding",
            "input" => "date",
            "n_components" => 3,
            "method" => Dict("type" => "", "max" => 365.0),
            "lambda" => 0.5,
            "suffix" => "gaussian"
        )

        invalid_method = "nonexistent_method"
        invalid_config = deepcopy(base_fields)
        invalid_config["method"]["type"] = invalid_method
        @test_throws ArgumentError Card(invalid_config)
    end

    function gauss_train_test(node::Node)
        card, params = get_card(node), get_model(node)
        expected_means = range(0, step = 1 / card.n_components, length = card.n_components)
        expected_sigma = step(expected_means) * card.lambda
        expected_d = card.method.max

        @test all([params["μ_$i"] == [v] for (i, v) in enumerate(expected_means)])
        @test params["σ"][1] ≈ expected_sigma
        @test params["d"][1] ≈ expected_d
    end

    _rem(x) = rem(x, 1, RoundNearest)
    function gauss_evaluate_test(result, node::Node, origin; processing)
        card = get_card(node)
        @test names(result) == union(names(origin), Pipelines.get_node_outputs(node))

        origin_column = origin[:, card.input]
        max_value = card.method.max
        preprocessed_values = processing.(origin_column)
        μs = range(0, step = 1 / card.n_components, length = card.n_components)
        σ = step(μs) * card.lambda
        for (i, μ) in enumerate(μs)
            expected_values = pdf.(Normal(0, σ), _rem.(preprocessed_values ./ max_value .- μ)) .* σ
            @test result[:, "$(card.input)_gaussian_$i"] ≈ expected_values
        end
    end

    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "gaussian_encoding.json"))
    card = Pipelines.Card(d["identity"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "origin" => "encoded", "No")
    gauss_train_test(node)
    result = DBInterface.execute(DataFrame, repo, "FROM encoded")
    gauss_evaluate_test(result, node, origin; processing = identity)
    @test Pipelines.get_node_outputs(node) == [
        "month_gaussian_1",
        "month_gaussian_2",
        "month_gaussian_3",
        "month_gaussian_4",
    ]
    @test Pipelines.get_node_inputs(node) == ["month"]

    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "gaussian_encoding.json"))
    card = Pipelines.Card(d["dayofweek"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "origin" => "encoded", "No")
    gauss_train_test(node)
    result = DBInterface.execute(DataFrame, repo, "FROM encoded")
    gauss_evaluate_test(result, node, origin; processing = x -> dayofweek(x) % 7) # SQL starts from Sunday = 0
    @test Pipelines.get_node_outputs(node) == ["date_gaussian_1", "date_gaussian_2", "date_gaussian_3"]
    @test Pipelines.get_node_inputs(node) == ["date"]

    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "gaussian_encoding.json"))
    card = Pipelines.Card(d["dayofyear"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "origin" => "encoded", "No")
    gauss_train_test(node)
    result = DBInterface.execute(DataFrame, repo, "FROM encoded")
    gauss_evaluate_test(result, node, origin; processing = dayofyear)
    @test Pipelines.get_node_outputs(node) == [
        "date_gaussian_1", "date_gaussian_2", "date_gaussian_3", "date_gaussian_4",
        "date_gaussian_5", "date_gaussian_6", "date_gaussian_7", "date_gaussian_8",
        "date_gaussian_9", "date_gaussian_10", "date_gaussian_11", "date_gaussian_12",
    ]
    @test Pipelines.get_node_inputs(node) == ["date"]

    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "gaussian_encoding.json"))
    card = Pipelines.Card(d["hour"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "origin" => "encoded", "No")
    gauss_train_test(node)
    result = DBInterface.execute(DataFrame, repo, "FROM encoded")
    gauss_evaluate_test(result, node, origin; processing = hour)
    @test Pipelines.get_node_outputs(node) == [
        "time_gaussian_1",
        "time_gaussian_2",
        "time_gaussian_3",
        "time_gaussian_4",
    ]
    @test only(Pipelines.get_node_inputs(node)) == "time"

    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "gaussian_encoding.json"))
    card = Pipelines.Card(d["minute"])
    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "origin" => "encoded", "No")
    gauss_train_test(node)
    result = DBInterface.execute(DataFrame, repo, "FROM encoded")
    gauss_evaluate_test(result, node, origin; processing = minute)
    @test Pipelines.get_node_outputs(node) == ["time_gaussian_1"]
    @test only(Pipelines.get_node_inputs(node)) == "time"
end

@testset "streamliner" begin
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "streamliner.json"))

    part_card = Pipelines.Card(d["partition"])
    part_node = Node(part_card)
    Pipelines.train_evaljoin!(repo, part_node, "selection" => "partition", "No")

    model_dir = joinpath(@__DIR__, "static", "model")
    training_dir = joinpath(@__DIR__, "static", "training")

    card = @with(
        Pipelines.PARSER => Pipelines.default_parser(),
        Pipelines.MODEL_DIR => model_dir,
        Pipelines.TRAINING_DIR => training_dir,
        Pipelines.Card(d["basic"])
    )

    node = Node(card)
    @test Pipelines.get_node_inputs(node) == ["No", "TEMP", "PRES", "Iws", "partition"]
    @test Pipelines.get_node_outputs(node) == ["Iws_hat"]

    Pipelines.train_evaljoin!(repo, node, "partition" => "prediction", "No")
    (; metadata) = get_model(node)
    res = metadata
    @test res["iteration"] == 4
    @test !res["resumed"]
    @test length(res["stats"][1]) == length(res["stats"][2]) == 2
    @test res["successful"]
    @test res["trained"]

    origin = DBInterface.execute(DataFrame, repo, "FROM partition")
    result = DBInterface.execute(DataFrame, repo, "FROM prediction")
    @test all(!ismissing, result.Iws_hat)
    @test nrow(origin) == nrow(result)

    card = @with(
        Pipelines.PARSER => Pipelines.default_parser(),
        Pipelines.MODEL_DIR => model_dir,
        Pipelines.TRAINING_DIR => training_dir,
        Pipelines.Card(d["classifier"])
    )

    node = Node(card)
    Pipelines.train_evaljoin!(repo, node, "partition" => "prediction", "No")
    (; metadata) = get_model(node)
    res = metadata
    @test res["iteration"] == 4
    @test !res["resumed"]
    @test length(res["stats"][1]) == length(res["stats"][2]) == 2
    @test res["successful"]
    @test res["trained"]

    origin = DBInterface.execute(DataFrame, repo, "FROM partition")
    result = DBInterface.execute(DataFrame, repo, "FROM prediction")
    @test names(result) == [
        "No", "year", "month", "day", "hour", "pm2.5", "DEWP", "TEMP", "PRES",
        "cbwd", "Iws", "Is", "Ir", "partition", "cbwd_hat",
    ]
    @test all(x -> x isa AbstractString, result.cbwd_hat)
    @test nrow(origin) == nrow(result)

    stats = Pipelines.report(repo, card, get_model(node))
    # lax tolerance to ensure that CI passes
    @test stats["training"]["accuracy"] ≈ 0.3 atol = 1.0e-1
    @test stats["validation"]["accuracy"] ≈ 0.3 atol = 1.0e-1
    @test stats["training"]["logitcrossentropy"] ≈ 2.8 atol = 2.0e-1
    @test stats["validation"]["logitcrossentropy"] ≈ 1.8 atol = 2.0e-1
    # the labels are added next to the sections a card already has
    labelled = run_report(node, "prediction")
    @test labelled["type"] == "streamliner"
    @test labelled["training"] == stats["training"]
    @test labelled["validation"] == stats["validation"]
end

# What a card's output specification tells a `through` chain: the columns it derives from, and
# what it writes forward and inverted.
@testset "output specifications" begin
    only_spec(card, args...) = only(Pipelines.output_spec(card, args...)).spec

    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "rescale.json"))
    rc = Pipelines.Card(d["zscore2"])
    # Forward it renames every input and target, which is what a chain follows.
    @test only_spec(rc).cols == ["TEMP", "PRES"]
    # Inverted it writes a fixed list, which nothing a chain carries can be derived into.
    @test Pipelines.get_node_outputs(invert(Node(rc))) == ["PRES_hat"]

    # A streamliner names its products even when there is one.
    d = JSON.parsefile(joinpath(@__DIR__, "static", "configs", "streamliner.json"))
    sc = @with(
        Pipelines.PARSER => Pipelines.default_parser(),
        Pipelines.MODEL_DIR => joinpath(@__DIR__, "static", "model"),
        Pipelines.TRAINING_DIR => joinpath(@__DIR__, "static", "training"),
        Pipelines.Card(d["basic"])
    )
    @test [g.name for g in Pipelines.output_spec(sc)] == ["prediction"]
end

# A model built against the funnel's sizes before any training: what Confirm asks of a card.
@testset "a model that cannot be built for its funnel" begin
    conv = """
    name = "basic"
    [components]
    model = [{ name = "conv", kernel = [3], pad = [1], features = 4 }, { name = "conv", kernel = [3], pad = [1] }]
    [loss]
    name = "mse"
    agg = "mean"
    """
    mktempdir() do dir
        cp(joinpath(@__DIR__, "static", "model", "dense.toml"), joinpath(dir, "dense.toml"))
        write(joinpath(dir, "conv.toml"), conv)
        card(model; inputs = ["TEMP", "PRES"]) = @with(
            Pipelines.PARSER => Pipelines.default_parser(),
            Pipelines.MODEL_DIR => dir,
            Pipelines.TRAINING_DIR => joinpath(@__DIR__, "static", "training"),
            Pipelines.Card(
                Dict{String, Any}(
                    "type" => "streamliner", "model" => Dict("type" => model, "features" => 4),
                    "training" => Dict("type" => "batched", "iterations" => 1),
                    "funnel" => Dict("order_by" => ["No"], "inputs" => inputs, "targets" => ["Iws"]),
                )
            )
        )
        # A dense model takes a row of columns.
        @test isnothing(Pipelines.model_issue(repo, card("dense"), "selection"))
        # A convolution needs an axis to slide along, which a row of columns does not have.
        issue = Pipelines.model_issue(repo, card("conv"), "selection")
        @test occursin("cannot be built for this funnel", issue.message)
        @test issue.input == [2] && issue.target == [1]
        # A categorical column counts as its distinct values, as the model will see it.
        @test Pipelines.model_issue(repo, card("conv"; inputs = ["TEMP", "cbwd"]), "selection").input == [5]
        # A column that is not in the table yet — an earlier card's output — counts as one.
        @test Pipelines.model_issue(repo, card("conv"; inputs = ["TEMP", "later"]), "selection").input == [2]
    end
end

# An architecture that yields two fields, standing in for the ones that live in packages this one
# cannot depend on. `spread` is as wide as the prediction, so it is written the same way.
struct TwoHeadSpec
    model::Vector{Any}
end
twohead(components::AbstractDict) = TwoHeadSpec(StreamlinerCore.parse_modules(components, (:model,))...)
function twohead_forward(modules, x)
    prediction = modules.model(x.input)
    return merge(x, (; prediction, spread = abs.(prediction)))
end
function StreamlinerCore.instantiate(spec::TwoHeadSpec, templates)
    input, output = StreamlinerCore.Shape(templates.input), StreamlinerCore.Shape(templates.target)
    model, _ = StreamlinerCore.chain(spec.model, input, output)
    return StreamlinerCore.Architecture(:TwoHead, twohead_forward, (; model))
end
StreamlinerCore.output_fields(::typeof(twohead)) = (:prediction, :spread)

@testset "streamliner, several products" begin
    parser = Pipelines.default_parser(
        plugins = [StreamlinerCore.Parser(models = Dict{String, Any}("twohead" => twohead))]
    )
    scoped(f) = @with(
        Pipelines.PARSER => parser,
        Pipelines.MODEL_DIR => joinpath(@__DIR__, "static", "model_twohead"),
        Pipelines.TRAINING_DIR => joinpath(@__DIR__, "static", "training"),
        f()
    )
    config(; kwargs...) = merge(
        Dict{String, Any}(
            "type" => "streamliner",
            "funnel" => Dict{String, Any}("order_by" => ["No"], "inputs" => ["TEMP", "PRES"], "targets" => ["Iws"]),
            "model" => Dict("type" => "twohead", "features" => 5),
            "training" => Dict("type" => "batched", "iterations" => 2),
            "partition" => "partition",
        ),
        Dict{String, Any}(string(k) => v for (k, v) in kwargs)
    )

    scoped() do
        # A model's fields are its card's products, and nothing said means all of them.
        card = Pipelines.Card(config())
        @test Pipelines.products(card) == ["prediction", "spread"]
        @test [g.name for g in Pipelines.output_spec(card)] == ["prediction", "spread"]
        node = Node(card)
        @test Pipelines.get_node_outputs(node) == ["Iws_hat", "Iws_spread"]

        # Both are written, not only reported.
        Pipelines.train_evaljoin!(repo, node, "partition" => "twoheaded", "No")
        result = DBInterface.execute(DataFrame, repo, "FROM twoheaded")
        @test "Iws_hat" in names(result) && "Iws_spread" in names(result)
        @test all(>=(0), result.Iws_spread)

        # A card with no model is refused at prediction, saying which of two cases it is.
        refusal(card, state) = try
            Pipelines.evaluate(repo, card, state, "partition" => "unsplit", "No"); nothing
        catch e
            e
        end
        # Never trained: a node holds no model until `train!`.
        untrained = refusal(card, nothing)
        @test untrained isa ArgumentError && occursin("not been trained", untrained.msg)
        # Trained without a partition: no row is set aside to validate on, so training succeeds
        # but keeps no model, and the refusal names `partition`.
        unsplit = Pipelines.Card(delete!(config(), "partition"))
        weightless = Pipelines.train(repo, unsplit, "partition", "No")
        @test isnothing(weightless.content)
        kept_none = refusal(unsplit, weightless)
        @test kept_none isa ArgumentError
        @test occursin("kept no model", kept_none.msg) && occursin("`partition`", kept_none.msg)

        # Narrowed, only the one asked for is written.
        one = Node(Pipelines.Card(config(select = ["spread"])))
        @test Pipelines.get_node_outputs(one) == ["Iws_spread"]
        Pipelines.train_evaljoin!(repo, one, "partition" => "oneheaded", "No")
        @test !("Iws_hat" in names(DBInterface.execute(DataFrame, repo, "FROM oneheaded")))

        # A field the model does not yield is refused as soon as the card's outputs are asked for,
        # which building a pipeline does for every node.
        @test_throws Pipelines.ProductError Pipelines.get_node_outputs(Node(Pipelines.Card(config(select = ["logvar"]))))

        # The funnel is described by its own fields, so a form can draw it and a schema can check it.
        ir = Pipelines.card_ir("streamliner")
        funnel = only(p for p in ir.properties if p.key == "funnel").value
        @test funnel.options == [""] && funnel.default_option == ""
        @test [p.key for p in funnel.objects[""].properties] ==
            ["order_by", "inputs", "input_transforms", "targets", "target_transforms", "input_paths", "target_paths"]
        schema = JSONSchema.Schema(Pipelines.card_schema("streamliner", ["No", "TEMP", "PRES", "Iws", "partition"]))
        good = config()
        @test isnothing(JSONSchema.validate(good, schema))
        # A funnel is closed: a misspelt key is a failure, not an ignored setting.
        bad = deepcopy(good); bad["funnel"]["inptus"] = ["TEMP"]
        @test !isnothing(JSONSchema.validate(bad, schema))
        bad = deepcopy(good); bad["funnel"]["input_transforms"] = Dict("TEMP" => "nosuch")
        @test !isnothing(JSONSchema.validate(bad, schema))
        bad = deepcopy(good); delete!(bad["funnel"], "inputs")
        @test !isnothing(JSONSchema.validate(bad, schema))

        # What the lists come to, for a form to offer a transform per column.
        transformed = deepcopy(good); transformed["funnel"]["input_transforms"] = Dict("TEMP" => "log")
        @test isnothing(JSONSchema.validate(transformed, schema))
        card = Pipelines.Card(transformed)
        @test Pipelines.resolved_lists(card) == Dict{String, Any}("inputs" => ["TEMP", "PRES"], "targets" => ["Iws"])
        @test isempty(Pipelines.resolved_lists(Pipelines.Card(Dict("type" => "trivial", "inputs" => ["a"], "outputs" => ["c"]))))

        # The schema carries the rule per model, so a form offers only what the chosen model has.
        rule = only(Pipelines.DashiBase.constraints(Pipelines.StreamlinerCard))
        @test rule["if"]["properties"]["model"]["properties"]["type"]["const"] == "twohead"
        @test rule["then"]["properties"]["select"]["items"]["enum"] == ["prediction", "spread"]
    end
end
