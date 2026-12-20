defmodule AshScylla.ReleaseBranchesTest do
  @moduledoc """
  Branch-level coverage for `AshScylla.Release`: the repo-start failure warning
  and the successful-migrate result inside `migrate_resource/3`.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AshScylla.Release

  defmodule SingleColumnResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.TestRepo)
      table("release_single_column_items")
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read])
    end
  end

  defmodule SequenceRepo do
    @moduledoc false

    def config,
      do: [nodes: ["127.0.0.1:1"], keyspace: "release_sequence_ks", connect_timeout: 100]

    def nodes, do: ["127.0.0.1:1"]
    def keyspace, do: "release_sequence_ks"

    def query(_query, _params, _opts) do
      count = Process.get(:release_sequence_queries, 0)
      Process.put(:release_sequence_queries, count + 1)

      if count == 0 do
        {:error, %{message: "unconfigured table release_sequence_items"}}
      else
        {:ok,
         %{
           content: [["id"]],
           columns: [{"system_schema", "columns", "column_name", nil}]
         }}
      end
    end
  end

  describe "migrate/3 resource results" do
    test "reports :ok when a planned change turns out to need no statements" do
      Process.delete(:release_sequence_queries)
      on_exit(fn -> AshScylla.Connection.stop(SequenceRepo) end)

      log =
        capture_log(fn ->
          assert :ok =
                   Release.migrate(SequenceRepo, [SequenceRepo],
                     create_keyspace: false,
                     resources: [SingleColumnResource],
                     dry_run: false
                   )
        end)

      assert log =~ "migrated successfully"
    end
  end

  defmodule EmptyNodesRepo do
    @moduledoc false

    def config, do: [nodes: [], keyspace: nil, connect_timeout: 50]
  end

  describe "ensure_repo_started/1 failures" do
    test "warns and continues when the temporary connection cannot start" do
      # A failing connection init exits; trap it so this test observes the
      # warning branch instead of being taken down by the linked process.
      previous = Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          assert :ok =
                   Release.migrate(EmptyNodesRepo, [EmptyNodesRepo],
                     create_keyspace: false,
                     resources: [],
                     dry_run: true
                   )
        end)

      assert log =~ "could not start repo connection"

      receive do
        {:EXIT, _pid, _reason} -> :ok
      after
        0 -> :ok
      end

      Process.flag(:trap_exit, previous)
    end
  end
end
