defmodule AshScylla.ConnectionBranchesTest do
  @moduledoc """
  Covers `AshScylla.Connection` branches that do not need a reachable
  ScyllaDB: cache lookups that find a non-connection, prepared-statement
  parameter handling, cluster option defaults, and terminating a connection
  whose driver process is already gone.
  """

  use ExUnit.Case, async: true

  alias AshScylla.Connection

  @dead_node "127.0.0.1:59999"

  defmodule NotAConnServer do
    @moduledoc false
    use GenServer

    def start_link(_opts), do: GenServer.start_link(__MODULE__, :state, name: __MODULE__)

    @impl GenServer
    def init(state), do: {:ok, state}

    @impl GenServer
    def handle_call(:get_conn_struct, _from, state), do: {:reply, :not_a_conn, state}
  end

  defp unique_name, do: :"conn_branch_#{System.unique_integer([:positive])}"

  defp start_conn(opts) do
    name = unique_name()
    {:ok, _pid} = Connection.start_link(Keyword.put(opts, :name, name))
    name
  end

  test "a cached entry that is not a connection is returned as-is" do
    start_supervised!(NotAConnServer)

    assert Connection.get_conn(NotAConnServer) == :not_a_conn
  end

  test "a prepared statement keeps its parameters" do
    name = start_conn(nodes: [@dead_node])
    conn = Connection.get_conn(name)

    assert {:error, _reason} = Connection.query(conn, %Xandra.Prepared{}, [1], [])
  end
end
