defmodule AshScylla.DataLayerReadPathTest do
  @moduledoc """
  The read path of `AshScylla.DataLayer`.

  Two things are asserted here:

    * a read returns *every* row the statement matches, not only the rows of
      the first page of server responses — the read path drains the pages
      through `query_all/3`, and applies the query's limit to the rows it
      accumulated;
    * a read that requests an offset is refused, because ScyllaDB has no
      `OFFSET` clause — an offset that is silently dropped would return an
      unfiltered result.
  """

  use ExUnit.Case, async: false

  alias AshScylla.DataLayer
  alias AshScylla.Query

  defmodule PagingRepo do
    @moduledoc """
    A repo that hands out the rows it was given, one page at a time.

    `query_all/3` returns every row it was given — the rows of all the pages
    the server would have sent. `query/3` returns only the first page, which
    is what a single-page read would have seen.
    """

    def start_link do
      Agent.start_link(fn -> [] end, name: __MODULE__)
    end

    def put(rows) do
      Agent.update(__MODULE__, fn _state -> rows end)
    end

    def take do
      Agent.get_and_update(__MODULE__, fn rows -> {rows, []} end)
    end

    def query(_query, _params, _opts \\ []) do
      case take() do
        [] -> {:ok, %Xandra.Page{content: [], columns: []}}
        rows -> {:ok, %Xandra.Page{content: Enum.take(rows, 3), columns: ["id", "name"]}}
      end
    end

    def query_all(_query, _params, _opts) do
      {:ok, %{rows: take(), columns: ["id", "name"]}}
    end
  end

  defmodule ReadResource do
    @moduledoc false

    use Ash.Resource,
      domain: nil,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl, only: [scylla: 1]

    scylla do
      repo(PagingRepo)
      table("read_path_items")
      keyspace("read_path_ks")
    end

    attributes do
      attribute(:id, :uuid, primary_key?: true, allow_nil?: false, public?: true, writable?: true)
      attribute(:name, :string, public?: true)
    end

    actions do
      defaults([:create, :read])
    end
  end

  setup do
    {:ok, pid} = PagingRepo.start_link()
    on_exit(fn -> if Process.alive?(pid), do: Agent.stop(pid) end)
    :ok
  end

  defp rows(count) do
    for index <- 1..count do
      %{id: Ash.UUID.generate(), name: "row-#{index}"}
    end
  end

  defp query(limit) do
    %Query{
      resource: ReadResource,
      repo: PagingRepo,
      table: "read_path_ks.read_path_items",
      limit: limit,
      filters: []
    }
  end

  describe "reads return every matching row" do
    test "a result that spans several server pages is returned in full" do
      PagingRepo.put(rows(12))

      assert {:ok, records} = DataLayer.run_query(query(nil), ReadResource)
      assert length(records) == 12
    end

    test "the query's limit is applied to the accumulated rows" do
      PagingRepo.put(rows(12))

      assert {:ok, records} = DataLayer.run_query(query(5), ReadResource)
      assert length(records) == 5
    end

    test "an empty result returns an empty list" do
      PagingRepo.put([])

      assert {:ok, records} = DataLayer.run_query(query(nil), ReadResource)
      assert records == []
    end
  end

  describe "offset" do
    test "a non-nil offset is refused with an explicit error" do
      assert_raise AshScylla.Error, ~r/OFFSET 10 is not supported/, fn ->
        DataLayer.offset(query(nil), 10, ReadResource)
      end
    end

    test "an offset of zero is passed through" do
      assert {:ok, %Query{}} = DataLayer.offset(query(nil), 0, ReadResource)
    end

    test "a nil offset is passed through" do
      assert {:ok, %Query{}} = DataLayer.offset(query(nil), nil, ReadResource)
    end
  end
end
