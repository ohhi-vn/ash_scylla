defmodule AshScylla.CrossDomainMigrationTest do
  @moduledoc """
  Migrations that span several domains.

  A migration generated for a resource of one domain is applied to the
  keyspace of that domain, so a single run can migrate several domains — and
  the run reports the domain each migration belongs to.
  """

  use ExUnit.Case, async: false

  require Logger

  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  @nodes ["127.0.0.1:9042"]

  @domain_a AshScylla.TestDomain
  @domain_b AshScylla.SecondTestDomain

  setup do
    conn = connect()

    if conn do
      for keyspace <- [
            "ash_scylla_test",
            "ash_scylla_second_test",
            "ash_scylla_second_repo_test",
            "ash_scylla_dev"
          ] do
        Xandra.execute(
          conn,
          "CREATE KEYSPACE IF NOT EXISTS #{keyspace} WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}"
        )
      end
    end

    on_exit(fn ->
      if is_pid(conn) and Process.alive?(conn) do
        try do
          Xandra.stop(conn)
        catch
          :exit, _reason -> :ok
        rescue
          _error -> :ok
        end
      end
    end)

    :ok
  end

  defp connect do
    host = System.get_env("SCYLLA_HOST") || "127.0.0.1"

    port =
      case System.get_env("SCYLLA_PORT") do
        nil -> 9042
        value -> String.to_integer(value)
      end

    case Xandra.start_link(nodes: ["#{host}:#{port}"]) do
      {:ok, conn} -> conn
      {:error, _} -> nil
    end
  end

  describe "migrations generated for two domains" do
    setup do
      tmp = AshScylla.Test.TmpDir.path()

      AshScylla.MigrationGenerator.generate(
        domains: [@domain_a, @domain_b],
        snapshot_path: Path.join(tmp, "snapshots"),
        migration_path: Path.join(tmp, "migrations"),
        name: "cross_domain",
        quiet: true,
        format: false
      )

      migrations =
        tmp
        |> Path.join("migrations/*.exs")
        |> Path.wildcard()
        |> Enum.sort()

      {:ok, migrations: migrations}
    end

    test "a migration is generated for each domain", %{migrations: migrations} do
      assert length(migrations) >= 2
    end

    test "each migration records the resource and the domain it belongs to", %{
      migrations: migrations
    } do
      for file <- migrations do
        [{module, _}] = Code.compile_file(file)

        target = AshScylla.Schema.target(module, "fallback")

        resources =
          Ash.Domain.Info.resources(@domain_a) ++ Ash.Domain.Info.resources(@domain_b)

        assert target.resource in resources
        assert target.domain in [@domain_a, @domain_b]
      end
    end

    test "a migration is applied to the keyspace of its own domain", %{migrations: migrations} do
      for file <- migrations do
        [{module, _}] = Code.compile_file(file)

        target = AshScylla.Schema.target(module, "fallback")
        statements = module.change() |> AshScylla.Schema.flatten()

        assert {:ok, _} =
                 AshScylla.Migrator.run(@nodes, statements,
                   keyspace: target.keyspace,
                   connect_timeout: 10_000
                 )
      end
    end
  end

  describe "the tables of the two domains" do
    setup do
      tmp = AshScylla.Test.TmpDir.path()

      AshScylla.MigrationGenerator.generate(
        domains: [@domain_a, @domain_b],
        snapshot_path: Path.join(tmp, "snapshots"),
        migration_path: Path.join(tmp, "migrations"),
        name: "cross_domain",
        quiet: true,
        format: false
      )

      for file <- tmp |> Path.join("migrations/*.exs") |> Path.wildcard() do
        [{module, _}] = Code.compile_file(file)

        target = AshScylla.Schema.target(module, "fallback")
        statements = module.change() |> AshScylla.Schema.flatten()

        {:ok, _} =
          AshScylla.Migrator.run(@nodes, statements,
            keyspace: target.keyspace,
            connect_timeout: 10_000
          )
      end

      :ok
    end

    test "each domain's table exists in its own keyspace" do
      conn = connect()

      for {keyspace, table} <- [
            {"ash_scylla_test", "test_resource"},
            {"ash_scylla_second_test", "second_domain_resources"}
          ] do
        {:ok, page} = Xandra.execute(conn, "SELECT * FROM #{keyspace}.#{table} LIMIT 1")
        assert page.content == []
      end
    end

    test "a table of one domain does not exist in the keyspace of the other" do
      conn = connect()

      assert {:error, %Xandra.Error{reason: :invalid}} =
               Xandra.execute(conn, "SELECT * FROM ash_scylla_second_test.test_resource LIMIT 1")

      assert {:error, %Xandra.Error{reason: :invalid}} =
               Xandra.execute(
                 conn,
                 "SELECT * FROM ash_scylla_test.second_domain_resources LIMIT 1"
               )
    end
  end
end
