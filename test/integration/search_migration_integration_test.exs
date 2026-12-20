defmodule AshScylla.SearchMigrationIntegrationTest do
  @moduledoc """
  Integration test for the search-tables migration lifecycle:

  1. `Extension.migrate/1` with `--dry-run` reports the search migration
  2. Real execution creates the three search tables in the keyspace
  3. Re-execution is idempotent (`CREATE TABLE IF NOT EXISTS`)

  Requires a running ScyllaDB instance via SCYLLA_DIRECT. Tagged :integration
  and excluded from default test runs.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached. The
  # reason is evaluated when this module is loaded, which is after
  # `test/test_helper.exs` has run, so the reachability probe is already
  # memoised.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()
  alias AshScylla.Search.Storage

  defp direct_connect?, do: System.get_env("SCYLLA_DIRECT") != nil

  defp scylla_nodes do
    host = System.get_env("SCYLLA_HOST") || "127.0.0.1"
    port = System.get_env("SCYLLA_PORT") || "9042"
    ["#{host}:#{port}"]
  end

  defp test_keyspace, do: "ash_scylla_search_migration_test"

  @search_migration_source """
  defmodule AshScylla.Migrations.CreateSearchTables do
    @moduledoc \"\"\"
    Migration for the AshScylla search engine tables.
    \"\"\"

    use AshScylla.Schema

    @impl AshScylla.Schema
    def change do
      [
        #{inspect(Storage.create_post_terms_cql(nil))},
        #{inspect(Storage.create_post_fields_cql(nil))},
        #{inspect(Storage.create_doc_stats_cql(nil))}
      ]
    end
  end
  """

  setup_all do
    if direct_connect?() do
      previous_env = Application.get_env(:ash_scylla, AshScylla.TestRepo)

      Application.put_env(:ash_scylla, AshScylla.TestRepo,
        nodes: scylla_nodes(),
        keyspace: test_keyspace(),
        connect_timeout: 15_000
      )

      case AshScylla.Connection.start_link(
             name: AshScylla.TestRepo,
             nodes: scylla_nodes(),
             keyspace: test_keyspace(),
             connect_timeout: 15_000
           ) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end

      on_exit(fn ->
        # The connection may already be gone — stopping it is best effort.
        try do
          AshScylla.Connection.stop(AshScylla.TestRepo)
        rescue
          _error -> :ok
        catch
          :exit, _reason -> :ok
        end

        Application.put_env(:ash_scylla, AshScylla.TestRepo, previous_env || [])
      end)

      :ok
    else
      :ok
    end
  end

  setup do
    if direct_connect?() do
      # Simulate the output of `mix ash.codegen` with search_enabled: true:
      # a search migration file in the repo's migrations directory.
      priv_dir = Path.join([File.cwd!(), "priv", "test_repo", "migrations"])
      File.mkdir_p!(priv_dir)

      migration_file =
        Path.join(priv_dir, "#{timestamp()}_create_search_tables.exs")

      File.write!(migration_file, @search_migration_source)

      on_exit(fn ->
        File.rm_rf!(Path.join([File.cwd!(), "priv", "test_repo"]))
      end)

      %{migration_file: migration_file}
    else
      :ok
    end
  end

  defp timestamp do
    {{y, m, d}, {hh, mm, ss}} = :calendar.universal_time()
    "#{y}#{pad(m)}#{pad(d)}#{pad(hh)}#{pad(mm)}#{pad(ss)}"
  end

  defp pad(i) when i < 10, do: <<?0, ?0 + i>>
  defp pad(i), do: to_string(i)

  test "dry run reports the search migration" do
    output =
      ExUnit.CaptureIO.capture_io(fn ->
        AshScylla.Extension.migrate(["--dry-run"])
      end)

    assert output =~ "create_search_tables"
    assert output =~ "DRY RUN"
    assert output =~ "3 statement(s)"
  end

  test "real execution creates tables and is idempotent", %{migration_file: migration_file} do
    assert File.exists?(migration_file)

    # First run creates the tables; auto-created keyspace comes with it.
    AshScylla.Extension.migrate([])

    assert tables_created?([
             "search_post_terms",
             "search_post_fields",
             "search_doc_stats"
           ])

    # Second run must succeed unchanged (idempotent DDL).
    AshScylla.Extension.migrate([])

    assert tables_created?([
             "search_post_terms",
             "search_post_fields",
             "search_doc_stats"
           ])
  end

  defp tables_created?(tables) do
    repo = AshScylla.TestRepo
    ks = test_keyspace()

    {:ok, %{rows: rows}} =
      repo.query_all(
        "SELECT table_name FROM system_schema.tables WHERE keyspace_name = ?",
        [ks]
      )

    existing = MapSet.new(rows, fn [name] -> name end)
    MapSet.subset?(MapSet.new(tables), existing)
  end
end
