defmodule AshScylla.MigrationGeneratorDiffTest do
  @moduledoc """
  Covers the snapshot-diff and operation-rendering branches of
  `AshScylla.MigrationGenerator`: added/removed attributes and indexes,
  dry-run reporting, `take_snapshots/1`, and the empty-resource path.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias AshScylla.MigrationGenerator

  defmodule DiffDomain do
    @moduledoc false
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

    resources do
      resource(AshScylla.MigrationGeneratorDiffTest.DiffResource)
    end
  end

  defmodule EmptyDomain do
    @moduledoc false
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false
  end

  defmodule DiffResource do
    @moduledoc false

    use Ash.Resource,
      domain: AshScylla.MigrationGeneratorDiffTest.DiffDomain,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.TestRepo)
      keyspace("diff_ks")
      table("diff_items")
      secondary_index(:name)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string)
      attribute(:age, :integer)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule QuotedDomain do
    @moduledoc false
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

    resources do
      resource(AshScylla.MigrationGeneratorDiffTest.TwoPartResource)
      resource(AshScylla.MigrationGeneratorDiffTest.ThreePartResource)
    end
  end

  defmodule TwoPartResource do
    @moduledoc false

    use Ash.Resource,
      domain: AshScylla.MigrationGeneratorDiffTest.QuotedDomain,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.TestRepo)
      table("outer.inner")
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule ThreePartResource do
    @moduledoc false

    use Ash.Resource,
      domain: AshScylla.MigrationGeneratorDiffTest.QuotedDomain,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.TestRepo)
      table("first.second.third")
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule NotAResource do
    @moduledoc false
  end

  defmodule NoPkDomain do
    @moduledoc false
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

    resources do
      resource(AshScylla.MigrationGeneratorDiffTest.NoPkResource)
    end
  end

  defmodule NoPkResource do
    @moduledoc false

    use Ash.Resource,
      domain: AshScylla.MigrationGeneratorDiffTest.NoPkDomain,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    resource do
      require_primary_key?(false)
    end

    scylla do
      repo(AshScylla.TestRepo)
      table("no_pk_items")
    end

    attributes do
      attribute(:name, :string)
    end

    actions do
      defaults([:read])
    end
  end

  @table "diff_ks.diff_items"

  defp tmp_dir do
    dir =
      Path.join(
        System.tmp_dir!(),
        "mig_diff_#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp snapshot_dir(tmp), do: Path.join(tmp, "test_repo")

  defp snapshot_key, do: "ash_scylla.migration_generator_diff_test.diff_resource"

  defp write_snapshot!(tmp, attributes, indexes) do
    dir = snapshot_dir(tmp)
    File.mkdir_p!(dir)

    data = %{
      "resource" => snapshot_key(),
      "table" => @table,
      "attributes" => attributes,
      "indexes" => indexes
    }

    File.write!(Path.join(dir, "#{snapshot_key()}.json"), Jason.encode!(data, pretty: true))
  end

  defp migration_contents(tmp) do
    tmp
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".exs"))
    |> Enum.map(&File.read!(Path.join(tmp, &1)))
    |> Enum.join("\n")
  end

  test "take_snapshots/1 records resource snapshots without migrations" do
    tmp = tmp_dir()

    MigrationGenerator.take_snapshots(domains: [DiffDomain], snapshot_path: tmp)

    snapshots = snapshot_dir(tmp) |> File.ls!()
    assert [_one] = snapshots
    assert hd(snapshots) == "#{snapshot_key()}.json"
    assert tmp |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".exs")) == []
  end

  test "a dry run reports generated snapshot and migration files" do
    tmp = tmp_dir()

    output =
      capture_io(fn ->
        MigrationGenerator.generate(
          domains: [DiffDomain],
          snapshot_path: tmp,
          migration_path: tmp,
          dry_run: true
        )
      end)

    assert output =~ "Resource snapshots generated for 1 resource(s)."
    assert output =~ "Snapshot:"
    assert output =~ "Migrations generated for 1 resource(s):"
    assert output =~ "CREATE TABLE IF NOT EXISTS"

    # Materialize the same generation; a second dry run then has nothing to
    # report and takes the empty report clauses.
    MigrationGenerator.generate(
      domains: [DiffDomain],
      snapshot_path: tmp,
      migration_path: tmp,
      dev: true
    )

    output =
      capture_io(fn ->
        MigrationGenerator.generate(
          domains: [DiffDomain],
          snapshot_path: tmp,
          migration_path: tmp,
          dry_run: true,
          dev: true
        )
      end)

    refute output =~ "Migrations generated"
    refute output =~ "Resource snapshots generated"
    assert output =~ "No changes detected"
  end

  test "a domain with no AshScylla resources reports it and stops" do
    output =
      capture_io(fn ->
        assert MigrationGenerator.generate(domains: [EmptyDomain]) == :ok
      end)

    assert output =~ "No AshScylla resources found."
  end

  test "an attribute missing from the snapshot is added and rendered up and down" do
    tmp = tmp_dir()

    write_snapshot!(
      tmp,
      [%{"name" => "id", "type" => "Ash.Type.UUID", "primary_key?" => true}],
      []
    )

    MigrationGenerator.generate(
      domains: [DiffDomain],
      snapshot_path: tmp,
      migration_path: tmp,
      dev: true
    )

    contents = migration_contents(tmp)

    assert contents =~ ~s(ALTER TABLE \\"diff_items\\" ADD \\"age\\" BIGINT)
    assert contents =~ ~s(ALTER TABLE \\"diff_items\\" ADD \\"name\\" TEXT)
  end

  test "an attribute no longer declared is detected as a schema change" do
    tmp = tmp_dir()

    write_snapshot!(
      tmp,
      [
        %{"name" => "id", "type" => "Ash.Type.UUID", "primary_key?" => true},
        %{"name" => "name", "type" => "Ash.Type.String"},
        %{"name" => "age", "type" => "Ash.Type.Integer"},
        %{"name" => "legacy", "type" => "Ash.Type.String"}
      ],
      []
    )

    MigrationGenerator.generate(
      domains: [DiffDomain],
      snapshot_path: tmp,
      migration_path: tmp,
      dev: true
    )

    # The removed attribute is an operation, so a migration is emitted and the
    # drop is rendered (commented, since dropping data is opt-in).
    contents = migration_contents(tmp)
    assert contents =~ "defmodule AshScylla.Migrations."
    assert contents =~ ~s(# ALTER TABLE \\"diff_items\\" DROP \\"legacy\\")

    updated =
      snapshot_dir(tmp)
      |> Path.join("#{snapshot_key()}_dev.json")
      |> File.read!()
      |> Jason.decode!()

    refute Enum.any?(updated["attributes"], &(&1["name"] == "legacy"))
  end

  test "an index no longer declared is removed and rendered up and down" do
    tmp = tmp_dir()

    write_snapshot!(
      tmp,
      [%{"name" => "id", "type" => "Ash.Type.UUID", "primary_key?" => true}],
      [%{"name" => "legacy_idx", "columns" => ["age"]}]
    )

    MigrationGenerator.generate(
      domains: [DiffDomain],
      snapshot_path: tmp,
      migration_path: tmp,
      dev: true
    )

    contents = migration_contents(tmp)

    assert contents =~ "# DROP INDEX IF EXISTS legacy_idx"
  end

  test "migration naming ignores dot-files when counting existing migrations" do
    tmp = tmp_dir()

    File.write!(Path.join(tmp, "20250101000000_migrate_old.exs"), "# old")
    File.write!(Path.join(tmp, "._20250101000000_migrate_old.exs"), "# apple double")

    MigrationGenerator.generate(
      domains: [DiffDomain],
      snapshot_path: tmp,
      migration_path: tmp,
      dev: true
    )

    files = tmp |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".exs"))

    # One pre-existing migration plus exactly one generated one.
    assert length(files) == 3

    assert Enum.count(
             files,
             &String.contains?(
               &1,
               "_migrate_ash_scylla_migration_generator_diff_test_diff_resource_2_dev.exs"
             )
           ) == 1
  end

  test "a dotted table name is quoted part by part" do
    tmp = tmp_dir()

    output =
      capture_io(fn ->
        MigrationGenerator.generate(
          domains: [QuotedDomain],
          snapshot_path: tmp,
          migration_path: tmp,
          dry_run: true
        )
      end)

    assert output =~ ~s(\\"outer\\".\\"inner\\")
    assert output =~ ~s(\\"first\\".\\"second\\".\\"third\\")
  end

  test "a resource without a primary key renders a table without a PRIMARY KEY clause" do
    tmp = tmp_dir()

    output =
      capture_io(fn ->
        MigrationGenerator.generate(
          domains: [NoPkDomain],
          snapshot_path: tmp,
          migration_path: tmp,
          dry_run: true
        )
      end)

    assert output =~ ~s(CREATE TABLE IF NOT EXISTS \\"no_pk_items\\")
    refute output =~ "PRIMARY KEY"
  end

  test "a domain entry that is not a resource is ignored" do
    domain = Module.concat(__MODULE__, :"BogusDomain#{System.unique_integer([:positive])}")

    source = """
    defmodule #{inspect(domain)} do
      use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

      resources do
        resource(AshScylla.MigrationGeneratorDiffTest.NotAResource)
      end
    end
    """

    # Spark verifies the declared entry and warns that it is not a DSL module;
    # that is the situation under test, so keep the warning out of the output.
    capture_io(:stderr, fn -> Code.compile_string(source) end)

    output =
      capture_io(fn ->
        assert MigrationGenerator.generate(domains: [domain]) == :ok
      end)

    assert output =~ "No AshScylla resources found."
  end

  test "generating a migration without a name is refused" do
    tmp = tmp_dir()

    assert_raise RuntimeError, ~r/Name must be provided/, fn ->
      MigrationGenerator.generate(
        domains: [DiffDomain],
        snapshot_path: tmp,
        migration_path: tmp
      )
    end
  end
end
