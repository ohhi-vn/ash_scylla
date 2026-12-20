defmodule AshScylla.DataLayerBranchCoverageTest do
  @moduledoc """
  Covers `AshScylla.DataLayer` branches that the feature-level tests do not
  reach: keyset read paths, autogeneration, plain-map result shapes, repo
  fallbacks, aggregate field shapes, and in-memory sorting.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias AshScylla.DataLayer
  alias AshScylla.Query

  @uuid "550e8400-e29b-41d4-a716-446655440000"

  # A repo whose responses are scripted per test (function responses are
  # sticky, so one dispatcher can serve any number of calls).
  defmodule ScriptedRepo do
    @moduledoc false

    def start, do: Agent.start_link(fn -> :queue.new() end, name: __MODULE__)

    def stop do
      case Process.whereis(__MODULE__) do
        nil -> :ok
        pid -> Agent.stop(pid)
      end
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    def enqueue(responses) when is_list(responses), do: Enum.each(responses, &enqueue/1)

    def enqueue(response), do: Agent.update(__MODULE__, &:queue.in(response, &1))

    def config, do: [page_size: 10]

    def query(query, params, opts \\ []) do
      case Agent.get_and_update(__MODULE__, fn q ->
             case :queue.out(q) do
               {{:value, fun}, _rest} when is_function(fun, 3) -> {fun, :queue.in(fun, q)}
               {{:value, response}, rest} -> {response, rest}
               {:empty, q} -> {{:error, :no_scripted_response}, q}
             end
           end) do
        fun when is_function(fun, 3) -> fun.(query, params, opts)
        response -> response
      end
    end
  end

  defmodule PageRepo do
    @moduledoc false

    @columns [
      {"ks", "paged_items", "bucket", :text},
      {"ks", "paged_items", "seq", :int},
      {"ks", "paged_items", "name", :text}
    ]

    def query(_query, _params, _opts \\ []) do
      {:ok,
       %Xandra.Page{
         content: [["b1", 1, "n"], ["b2", 2, "m"]],
         columns: @columns
       }}
    end
  end

  defmodule ThreeTupleColumnsRepo do
    @moduledoc false

    def query(_query, _params, _opts \\ []) do
      {:ok,
       %Xandra.Page{
         content: [["b1", 1, "n"]],
         columns: [{"ks", "paged_items", "bucket"}, {"ks", "paged_items", "seq"}]
       }}
    end
  end

  defmodule BareRowsRepo do
    @moduledoc false
    def query_all(_query, _params, _opts), do: {:ok, [["b1", 1, "n"]]}
  end

  defmodule IndexedResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl, only: [scylla: 1]

    scylla do
      repo(AshScylla.TestRepo)
      table("indexed_items")
      keyspace("indexed_ks")
      secondary_index(:status)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:status, :string, public?: true)
      attribute(:name, :string, public?: true)
    end

    actions do
      defaults([:create, :read, :update, :destroy])
    end
  end

  defmodule CrudResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl, only: [scylla: 1]

    scylla do
      repo(ScriptedRepo)
      table("crud_items")
      keyspace("crud_ks")
      lwt(true)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
    end

    actions do
      defaults([:create, :read, :update, :destroy])
    end
  end

  defmodule AtomAttributeResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    attributes do
      uuid_primary_key(:id)
      attribute(:status, :atom, public?: true)
    end
  end

  defmodule RaisingFlagRepo do
    @moduledoc false
    def config, do: raise("config exploded")
    def nodes, do: ["127.0.0.1:9042"]
    def keyspace, do: "flag_ks"
    def disable_lwt?, do: raise("flag exploded")
  end

  defmodule LwtResource do
    @moduledoc false
    def __ash_scylla__(:repo), do: RaisingFlagRepo
    def __ash_scylla__(:lwt), do: true
    def __ash_scylla__(_), do: nil
  end

  defmodule NoRepoLwtResource do
    @moduledoc false
    def __ash_scylla__(:lwt), do: true
    def __ash_scylla__(_), do: nil
  end

  defmodule NoRepoResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
    end
  end

  defmodule RaisingConfigResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl, only: [scylla: 1]

    scylla do
      repo(RaisingFlagRepo)
      table("raising_items")
      keyspace("flag_ks")
    end

    attributes do
      uuid_primary_key(:id)
    end
  end

  setup do
    {:ok, _pid} = ScriptedRepo.start()
    on_exit(fn -> ScriptedRepo.stop() end)
    :ok
  end

  defp page(rows, columns \\ nil), do: {:ok, %Xandra.Page{content: rows, columns: columns}}

  defp base_query(overrides \\ []) do
    Map.merge(
      %Query{
        resource: AshScylla.PagedResource,
        repo: PageRepo,
        table: "paged_items",
        filters: [],
        sorts: [],
        limit: nil,
        select: nil,
        distinct: nil,
        keyset: nil,
        keyset_clause: nil,
        aggregates: [],
        group_by: nil,
        context: %{}
      },
      Map.new(overrides)
    )
  end

  defp cursor(values), do: values |> :erlang.term_to_binary() |> Base.encode64()

  describe "keyset read paths" do
    test "the first page of a keyset read requires a restricted partition" do
      query =
        base_query(
          filters: [%{operator: :eq, left: %{name: :bucket}, right: %{value: "b1"}}],
          keyset: %{cursor: nil, direction: :after},
          limit: 2
        )

      assert {:ok, records} = DataLayer.run_query(query, AshScylla.PagedResource)
      assert length(records) == 2
    end

    test "the first page without a restricted partition is refused" do
      query = base_query(keyset: %{cursor: nil, direction: :after}, limit: 2)

      assert {:error, %AshScylla.Error{message: message}} =
               DataLayer.run_query(query, AshScylla.PagedResource)

      assert message =~ "cannot be ordered"
    end

    test "a cursor is decoded into a keyset clause" do
      query =
        base_query(
          keyset: %{cursor: cursor(["b1", 1]), direction: :after},
          limit: 2
        )

      assert {:ok, records} = DataLayer.run_query(query, AshScylla.PagedResource)
      assert length(records) == 2
    end

    test "a malformed cursor is refused" do
      query = base_query(keyset: %{cursor: "!!!", direction: :after}, limit: 2)

      assert {:error, %Ash.Error.Page.InvalidKeyset{}} =
               DataLayer.run_query(query, AshScylla.PagedResource)
    end
  end

  describe "read result shapes" do
    test "a repo returning bare rows instead of a page map is accepted" do
      query = base_query(repo: BareRowsRepo)

      assert {:ok, [record]} = DataLayer.run_query(query, AshScylla.PagedResource)
      assert record.bucket == "b1"
    end

    test "three-tuple column metadata is understood" do
      query = base_query(repo: ThreeTupleColumnsRepo)

      assert {:ok, [record]} = DataLayer.run_query(query, AshScylla.PagedResource)
      assert record.bucket == "b1"
      assert record.seq == 1
    end

    test "a map sort entry is applied in memory when ORDER BY is dropped" do
      query =
        base_query(
          resource: IndexedResource,
          table: "indexed_ks.indexed_items",
          filters: [%{operator: :eq, left: %{name: :status}, right: %{value: "active"}}],
          sorts: [%{field: :status}, {:name, :asc}]
        )

      assert {:ok, _records} = DataLayer.run_query(query, IndexedResource)
    end
  end

  describe "repo fallbacks" do
    test "a repo flag that raises counts as not set" do
      assert DataLayer.prefer_transaction?(LwtResource)
    end

    test "a resource with no repo counts the flag as not set" do
      assert DataLayer.prefer_transaction?(NoRepoLwtResource)
    end

    test "a read on a resource with no repo still builds its options" do
      query = base_query(resource: NoRepoResource, table: "no_repo_items")

      assert {:ok, _records} = DataLayer.run_query(query, NoRepoResource)
    end

    test "a repo whose config raises falls back to no settings" do
      query =
        base_query(
          resource: RaisingConfigResource,
          table: "flag_ks.raising_items"
        )

      assert {:ok, _records} = DataLayer.run_query(query, RaisingConfigResource)
    end
  end

  describe "record conversion" do
    test "an atom attribute decodes a string into an atom" do
      record =
        DataLayer.to_ash_record_public(
          %{"id" => @uuid, "status" => "active"},
          AtomAttributeResource
        )

      assert record.status == :active
    end
  end

  describe "create/2 with autogeneration" do
    test "a missing uuid primary key is generated" do
      ScriptedRepo.enqueue([
        fn query, params, _opts ->
          if query =~ "INSERT" do
            send(self(), {:insert, query, params})
            page([])
          else
            page([[Ash.UUID.generate()]], [{"crud_ks", "crud_items", "id", :uuid}])
          end
        end
      ])

      changeset = %Ash.Changeset{
        attributes: %{name: "n"},
        filter: nil,
        atomics: [],
        casted_attributes: %{},
        data: %CrudResource{}
      }

      assert {:ok, record} = DataLayer.create(CrudResource, changeset)
      assert is_binary(record.id)

      assert_received {:insert, _query, params}

      assert Enum.any?(params, fn
               {"uuid", <<_::128>>} -> true
               _ -> false
             end)
    end
  end

  describe "create/2 plain-map result shapes" do
    test "a plain map with a row and no columns is read positionally" do
      ScriptedRepo.enqueue([page([]), {:ok, %{content: [[@uuid]]}}])

      changeset = %Ash.Changeset{
        attributes: %{id: @uuid},
        filter: nil,
        atomics: [],
        casted_attributes: %{}
      }

      assert {:ok, record} = DataLayer.create(CrudResource, changeset)
      assert record.id == @uuid
    end

    test "a plain map with an empty row list is not-found" do
      ScriptedRepo.enqueue([page([]), {:ok, %{content: []}}])

      changeset = %Ash.Changeset{
        attributes: %{id: @uuid},
        filter: nil,
        atomics: [],
        casted_attributes: %{}
      }

      assert {:error, error} = DataLayer.create(CrudResource, changeset)
      assert error.message =~ "Record not found"
    end

    test "a plain map with nil content is not-found" do
      ScriptedRepo.enqueue([page([]), {:ok, %{content: nil}}])

      changeset = %Ash.Changeset{
        attributes: %{id: @uuid},
        filter: nil,
        atomics: [],
        casted_attributes: %{}
      }

      assert {:error, error} = DataLayer.create(CrudResource, changeset)
      assert error.message =~ "Record not found"
    end
  end

  describe "update/2 fetch failures" do
    test "a no-op update reports the fetch error" do
      ScriptedRepo.enqueue([page([])])

      changeset = %Ash.Changeset{
        attributes: %{},
        filter: nil,
        atomics: [],
        casted_attributes: %{},
        data: %CrudResource{id: @uuid}
      }

      assert {:error, %AshScylla.Error.ScyllaError{}} =
               DataLayer.update(CrudResource, changeset)
    end

    test "a successful update reports the fetch error" do
      ScriptedRepo.enqueue([page([[true]]), page([])])

      changeset = %Ash.Changeset{
        attributes: %{name: "n"},
        filter: nil,
        atomics: [],
        casted_attributes: %{},
        data: %CrudResource{id: @uuid}
      }

      assert {:error, %AshScylla.Error.ScyllaError{}} =
               DataLayer.update(CrudResource, changeset)
    end

    test "a failed condition probe is treated as a stale record" do
      ScriptedRepo.enqueue([{:error, :probe_failed}])

      changeset = %Ash.Changeset{
        attributes: %{name: "n"},
        filter: %{operator: :eq, left: %{name: :id}, right: %{value: @uuid}},
        atomics: [],
        casted_attributes: %{},
        data: %CrudResource{id: @uuid}
      }

      assert {:error, %Ash.Error.Changes.StaleRecord{}} =
               DataLayer.update(CrudResource, changeset)
    end

    test "a reference with an attribute struct names the filter column" do
      ScriptedRepo.enqueue([
        page([[1]]),
        page([[true]]),
        page([[Ash.UUID.generate()]], [{"crud_ks", "crud_items", "id", :uuid}])
      ])

      changeset = %Ash.Changeset{
        attributes: %{name: "n"},
        filter: %{
          operator: :eq,
          left: %Ash.Query.Ref{attribute: %{name: :id}},
          right: %{value: @uuid}
        },
        atomics: [],
        casted_attributes: %{},
        data: %CrudResource{id: @uuid}
      }

      assert {:ok, _record} = DataLayer.update(CrudResource, changeset)
    end
  end

  describe "Ash.Extension install/5" do
    test "delegates to the extension" do
      {expected, _output} =
        with_io(fn ->
          AshScylla.Extension.install(
            nil,
            AshScylla.TestResource,
            AshScylla.TestResource,
            "lib/test.ex",
            ["--dry-run"]
          )
        end)

      {actual, _output} =
        with_io(fn ->
          DataLayer.install(
            nil,
            AshScylla.TestResource,
            AshScylla.TestResource,
            "lib/test.ex",
            ["--dry-run"]
          )
        end)

      assert actual == expected
    end
  end
end
