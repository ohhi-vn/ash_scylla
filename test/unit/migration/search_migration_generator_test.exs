defmodule AshScylla.SearchMigrationGeneratorTest do
  use ExUnit.Case, async: false

  alias AshScylla.MigrationGenerator

  defmodule SearchRepo do
    use AshScylla.Repo, otp_app: :ash_scylla
  end

  defmodule SearchDomain do
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

    resources do
      resource(AshScylla.SearchMigrationGeneratorTest.SearchDoc)
    end
  end

  defmodule SearchDoc do
    use Ash.Resource,
      domain: AshScylla.SearchMigrationGeneratorTest.SearchDomain,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.SearchMigrationGeneratorTest.SearchRepo)
      table("searchable_docs")
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:title, :string)
    end
  end

  setup do
    Application.put_env(:ash_scylla, AshScylla.SearchMigrationGeneratorTest.SearchRepo,
      nodes: ["127.0.0.1:9042"],
      keyspace: "search_migration_test_ks",
      search_enabled: true
    )

    on_exit(fn ->
      Application.delete_env(:ash_scylla, AshScylla.SearchMigrationGeneratorTest.SearchRepo)
    end)

    :ok
  end

  # Point domain discovery at the given domains so the generator resolves the
  # repo from those domains' resources (test_helper.exs registers the default
  # test domains globally).
  defp override_domains!(domains) do
    previous = Application.get_env(:ash_scylla, :ash_domains)
    Application.put_env(:ash_scylla, :ash_domains, domains)

    on_exit(fn ->
      Application.put_env(:ash_scylla, :ash_domains, previous)
    end)

    :ok
  end

  defp tmp_dir(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    dir
  end

  defp migration_files(dir) do
    dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".exs"))
  end

  defp snapshot_files(dir) do
    Path.join(dir, "search_repo")
    |> File.ls!()
    |> Enum.filter(&String.starts_with?(&1, "search"))
  end

  describe "search migration emission" do
    test "emits a search migration and marker when search_enabled: true" do
      tmp = tmp_dir("search_mig")
      override_domains!([AshScylla.SearchMigrationGeneratorTest.SearchDomain])

      MigrationGenerator.generate(
        domains: [SearchDomain],
        migration_path: tmp,
        snapshot_path: tmp,
        dev: true
      )

      exs_files = migration_files(tmp)
      assert length(exs_files) == 2

      search_file =
        Enum.find(exs_files, &String.contains?(&1, "create_search_tables"))

      assert search_file, "expected a search migration file, got: #{inspect(exs_files)}"

      contents = File.read!(Path.join(tmp, search_file))

      assert contents =~ "AshScylla.Migrations.CreateSearchTables"
      assert contents =~ ~r/CREATE TABLE IF NOT EXISTS .*search_post_terms/
      assert contents =~ ~r/CREATE TABLE IF NOT EXISTS .*search_post_field_terms/
      assert contents =~ ~r/CREATE TABLE IF NOT EXISTS .*search_post_fields/
      assert contents =~ ~r/CREATE TABLE IF NOT EXISTS .*search_doc_stats/

      # Table names must be unqualified so the migration works for any
      # environment keyspace.
      refute contents =~ "search_migration_test_ks"

      assert snapshot_files(tmp) == ["search_dev.json"]
    end

    test "generated DDL matches the runtime DDL" do
      tmp = tmp_dir("search_mig_parity")
      override_domains!([AshScylla.SearchMigrationGeneratorTest.SearchDomain])

      MigrationGenerator.generate(
        domains: [SearchDomain],
        migration_path: tmp,
        snapshot_path: tmp,
        dev: true
      )

      search_file =
        tmp
        |> migration_files()
        |> Enum.find(&String.contains?(&1, "create_search_tables"))

      contents = File.read!(Path.join(tmp, search_file))

      runtime_statements = [
        AshScylla.Search.Storage.create_post_terms_cql(nil),
        AshScylla.Search.Storage.create_post_field_terms_cql(nil),
        AshScylla.Search.Storage.create_post_fields_cql(nil),
        AshScylla.Search.Storage.create_doc_stats_cql(nil)
      ]

      # The migration embeds each runtime statement as an escaped Elixir
      # string literal, so exact parity is a substring check per statement.
      for cql <- runtime_statements do
        escaped =
          cql
          |> String.replace("\\", "\\\\")
          |> String.replace("\"", "\\\"")
          |> String.replace("\n", "\\n")

        assert contents =~ escaped
      end

      assert length(Regex.scan(~r/CREATE TABLE IF NOT EXISTS/, contents)) ==
               length(runtime_statements)
    end

    test "repeat codegen does not duplicate the search migration" do
      tmp = tmp_dir("search_mig_repeat")

      override_domains!([AshScylla.SearchMigrationGeneratorTest.SearchDomain])

      opts = [
        domains: [SearchDomain],
        migration_path: tmp,
        snapshot_path: tmp,
        dev: true
      ]

      MigrationGenerator.generate(opts)
      assert length(migration_files(tmp)) == 2

      MigrationGenerator.generate(opts)

      # Second run: no resource changes and the marker exists, so no new
      # migration files (and the marker is not duplicated).
      assert migration_files(tmp) |> length() == 2
      assert snapshot_files(tmp) == ["search_dev.json"]
    end

    test "snapshots_only does not write the marker or migration" do
      tmp = tmp_dir("search_mig_snapshots")

      override_domains!([AshScylla.SearchMigrationGeneratorTest.SearchDomain])

      MigrationGenerator.generate(
        domains: [SearchDomain],
        snapshot_path: tmp,
        snapshots_only: true
      )

      refute File.exists?(Path.join([tmp, "search_repo", "search.json"]))
      assert migration_files(tmp) == []
    end

    test "dry run prints the search migration without writing files" do
      tmp = tmp_dir("search_mig_dry")

      override_domains!([AshScylla.SearchMigrationGeneratorTest.SearchDomain])

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          MigrationGenerator.generate(
            domains: [SearchDomain],
            migration_path: tmp,
            snapshot_path: tmp,
            dev: true,
            dry_run: true
          )
        end)

      assert output =~ "search_doc_stats"
      assert output =~ "search_post_field_terms"
      assert migration_files(tmp) == []
      refute File.exists?(Path.join([tmp, "search_repo", "search.json"]))
    end
  end

  describe "search disabled by default" do
    test "generates no search DDL when the flag is absent" do
      tmp = tmp_dir("search_mig_disabled")
      override_domains!([AshScylla.TestDomain])

      MigrationGenerator.generate(
        domains: [AshScylla.TestDomain],
        migration_path: tmp,
        snapshot_path: tmp,
        dev: true
      )

      refute Enum.any?(migration_files(tmp), &String.contains?(&1, "create_search_tables"))
      refute File.exists?(Path.join([tmp, "test_repo", "search.json"]))
    end
  end
end
