defmodule AshScylla.MixProject do
  use Mix.Project

  def project do
    [
      app: :ash_scylla,
      version: "2.0.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      test_paths: ["test"],
      test_load_filters: [&String.ends_with?(&1, "_test.exs")],
      test_ignore_filters: [&String.starts_with?(&1, "test/support/")],
      dialyzer: [
        plt_add_apps: [:ex_unit, :mix],
        flags: [:unmatched_returns, :error_handling, :underspecs]
      ],
      name: "AshScylla",
      source_url: "https://github.com/ohhi-vn/ash_scylla",
      homepage_url: "https://ohhi.vn",
      docs: docs(),
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      test_coverage: [
        tool: Mix.Tasks.Test.Coverage,
        output: "cover",
        # The default gate is the unit gate: what the suite reaches without a
        # database. The combined unit+integration run is gated at 95% in CI,
        # where ScyllaDB is provisioned, by setting
        # ASH_SCYLLA_COVERAGE_THRESHOLD=95 for that run.
        summary: [threshold: coverage_threshold()],
        ignore_modules: [
          # Test fixtures only: modules compiled from `test/support` (plus
          # the `Inspect` implementations generated for fixture resources).
          # Production modules are never excluded here, so the coverage
          # number reflects production code.
          ~r"^Inspect\.",
          ~r"^MyApp\.",
          ~r"^AshScylla\.Test",
          ~r"^AshScylla\.SecondTest",
          ~r"^AshScylla\.ThirdTest",
          ~r"^AshScylla\.(Aggregate|Collection|Lock|Paged|PagedRead|Tenant|Text|Timeout|Ttl|Write|KeyspaceTenant)(Domain|Resource|Repo)?(\.|$)",
          ~r"^AshScylla\.DataLayer\.MultiDomainTest\.",
          ~r"^AshScylla\.SchemaFixtures(\.|$)",
          AshScylla.ScyllaContainer
        ]
      ],
      consolidate_protocols: Mix.env() != :test,
      test_elixirc_options: [debug_info: true]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # The coverage gate. The unit run is gated at the level it reaches without a
  # database; the combined unit+integration run is gated at 95% by CI setting
  # ASH_SCYLLA_COVERAGE_THRESHOLD.
  defp coverage_threshold do
    case System.get_env("ASH_SCYLLA_COVERAGE_THRESHOLD") do
      nil -> 93
      value -> String.to_integer(value)
    end
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {AshScylla.Application, []}
    ]
  end

  defp package do
    [
      description: "An Ash Framework data layer for ScyllaDB/Apache Cassandra using Xandra",
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => "https://github.com/ohhi-vn/ash_scylla",
        "Documentation" => "https://hexdocs.pm/ash_scylla",
        "ScyllaDB" => "https://www.scylladb.com/",
        "Ash Framework" => "https://ash-hq.org/"
      },
      files: ~w(lib .formatter.exs mix.exs README* LICENSE*)
    ]
  end

  defp docs do
    [
      main: "AshScylla",
      logo: "assets/logo.svg",
      extras: [
        "README.md",
        "guides/USAGE_GUIDE.md",
        "guides/DEV_GUIDE.md",
        "guides/PRODUCTION_GUIDE.md",
        "guides/IMPLEMENTATION_SUMMARY.md",
        "guides/ERROR_HANDLING.md"
      ],
      groups_for_modules: [
        Core: [
          AshScylla,
          AshScylla.DataLayer,
          AshScylla.Query
        ],
        "Schema Helpers": [
          AshScylla.Migration
        ],
        "Data Layer Modules": [
          AshScylla.DataLayer.Dsl,
          AshScylla.DataLayer.QueryBuilder,
          AshScylla.DataLayer.Batch,
          AshScylla.DataLayer.FilterValidator,
          AshScylla.DataLayer.MaterializedView,
          AshScylla.DataLayer.SecondaryIndex,
          AshScylla.DataLayer.Pagination,
          AshScylla.DataLayer.Udt,
          AshScylla.DataLayer.Collection,
          AshScylla.DataLayer.SchemaMigration,
          AshScylla.DataLayer.Compression,
          AshScylla.DataLayer.QueryOptimizer
        ],
        "Repo Helpers": [
          AshScylla.Repo,
          AshScylla.Release,
          AshScylla.Extension
        ],
        Performance: [
          AshScylla.PreparedStatementCache
        ],
        Observability: [
          AshScylla.Telemetry
        ],
        "Error Handling": [
          AshScylla.Error,
          AshScylla.Error.ScyllaError
        ],
        "Full-Text Search": [
          AshScylla.Search,
          AshScylla.Search.Storage,
          AshScylla.Search.Analyzer,
          AshScylla.Search.Analyzer.Tokenizer,
          AshScylla.Search.Analyzer.Normalizer,
          AshScylla.Search.Analyzer.StopWords,
          AshScylla.Search.Analyzer.Stemmer,
          AshScylla.Search.Indexer,
          AshScylla.Search.Indexer.Builder,
          AshScylla.Search.Indexer.Updater,
          AshScylla.Search.Indexer.Deleter,
          AshScylla.Search.Query.Parser,
          AshScylla.Search.Query.Planner,
          AshScylla.Search.Query.BooleanEngine,
          AshScylla.Search.Query.Ranking,
          AshScylla.Search.Query.Paginator
        ]
      ]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ash, "~> 3.33"},
      {:xandra, "~> 0.20"},
      # Dev/test-only pins with override to keep dependency resolution stable
      # for credo/dialyzer tooling without affecting the published package.
      {:decimal, "~> 3.1", override: true, only: [:dev, :test]},
      # Dev/test-only pin with override to keep dependency resolution stable
      # for credo/dialyzer tooling without affecting the published package.
      {:hackney, "~> 4.3", override: true, only: [:dev, :test]},
      {:testcontainer_ex, "~> 0.9", only: [:test], runtime: false},
      {:stream_data, "~> 1.0"},
      {:benchee, "~> 1.5", only: [:dev, :test]},
      {:benchee_html, "~> 1.0", only: [:dev, :test]},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},

      # Code quality
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_dna, "~> 1.5", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      "test.ci": [
        "credo --strict",
        # Mix tasks run once per invocation, so re-enable Credo for the
        # second (tests) config run.
        "run --eval \"Mix.Task.reenable(\\\"credo\\\"); Mix.Tasks.Credo.run([\\\"--strict\\\", \\\"-C\\\", \\\"tests\\\"])\"",
        "test --exclude integration"
      ],

      # The default `mix test` runs the tests that do not need a database.
      test: ["test --exclude integration"],
      "test.unit": ["test --exclude integration"],

      # The database-backed tests. They are skipped (not silently passed) when
      # no database is reachable; see `AshScylla.Test.Database`.
      "test.integration": ["test --only integration"],

      # The database-backed tests against an already-running ScyllaDB.
      "test.integration.direct": [
        "run --eval \"System.put_env(\\\"SCYLLA_DIRECT\\\", \\\"1\\\")\"",
        "test --only integration"
      ],

      # The database-backed tests against an already-running ScyllaDB, failing
      # the run when the database cannot be reached. This is what CI uses: a
      # broken database service must not look like a green suite.
      "test.integration.required": [
        "run --eval \"System.put_env(\\\"SCYLLA_DIRECT\\\", \\\"1\\\")\"",
        "run --eval \"System.put_env(\\\"ASH_SCYLLA_REQUIRE_DATABASE\\\", \\\"1\\\")\"",
        "test --only integration"
      ],
      "test.integration.apple_container": [
        "run --eval \"System.put_env(\\\"CONTAINER_ENGINE\\\", \\\"apple_container\\\")\"",
        "test --only integration"
      ],

      # Every test, database-backed ones included.
      "test.all": ["test --include integration"],

      # Testing & Coverage
      coveralls: ["test --cover", "coveralls.html"],
      # Code Quality
      quality: [
        "format --check-formatted",
        "credo --strict",
        # Mix tasks run once per invocation, so re-enable Credo for the
        # second (tests) config run.
        "run --eval \"Mix.Task.reenable(\\\"credo\\\"); Mix.Tasks.Credo.run([\\\"--strict\\\", \\\"-C\\\", \\\"tests\\\"])\"",
        "dialyzer"
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [
        "test.all": :test,
        "test.ci": :test,
        "test.unit": :test,
        "test.integration": :test,
        "test.integration.direct": :test,
        "test.integration.required": :test,
        "test.integration.apple_container": :test
      ]
    ]
  end
end
