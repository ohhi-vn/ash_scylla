# Copyright [2024] AshScylla Contributors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT REQUIRED WARRANTIES OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule AshScylla.Connection do
  @moduledoc """
  GenServer wrapper for Xandra connections.

  Provides a process-based connection to ScyllaDB/Cassandra via Xandra,
  supporting both single-node and cluster connection modes.

  ## Usage

      {:ok, pid} = AshScylla.Connection.start_link(nodes: ["127.0.0.1:9042"])
      AshScylla.Connection.query(pid, "SELECT * FROM system.local", [])
      AshScylla.Connection.stop(pid)

  ## Options

  - `:name` — Register the connection under a name (for `get_conn/1`)
  - `:nodes` — List of ScyllaDB nodes
  - `:keyspace` — Default keyspace for the connection
  - `:connect_timeout` — TCP connection timeout in ms (default: 5000)

  ## Cluster Mode

  When multiple nodes are provided, Xandra.Cluster is used for
  automatic node discovery and load balancing.

  ### Single-node connection

      children = [
        {AshScylla.Connection, name: MyApp.Scylla, nodes: ["127.0.0.1:9042"], keyspace: "my_app"}
      ]

      {:ok, conn} = AshScylla.Connection.start_link(nodes: ["127.0.0.1:9042"], keyspace: "my_app")

  ### Multi-node cluster connection

  All nodes must use the same port:

      children = [
        {AshScylla.Connection,
          name: MyApp.Scylla,
          nodes: ["scylla-1:9042", "scylla-2:9042", "scylla-3:9042"],
          keyspace: "my_app",
          pool_size: 10}
      ]

  ### Cluster Mode Details

  When multiple nodes are provided, `AshScylla.Connection` uses `Xandra.Cluster`
  for load balancing and fault tolerance.

  **Important:** Xandra.Cluster requires all nodes to share the same port.
  It uses a single `autodiscovered_nodes_port` for all discovered peers
  (Scylla/Cassandra `system.peers` does not advertise ports).

  If nodes have different ports, `AshScylla.Connection` falls back to a
  single-node connection to the first node and logs a warning.
  """
  require Logger

  use GenServer

  defstruct [:conn, :keyspace, :nodes, :keyspace_used, :cluster?]

  @type t :: %__MODULE__{
          conn: pid(),
          keyspace: String.t() | nil,
          nodes: [String.t()],
          keyspace_used: boolean(),
          cluster?: boolean()
        }

  # Client API

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name)
    gen_server_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_server_opts)
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    %{
      id: name,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  # Cache key for :persistent_term fast-path reads of the conn struct.
  @persistent_key_prefix {__MODULE__, :conn_struct}

  defp persistent_key(name), do: {@persistent_key_prefix, name}

  # Caches the conn struct in :persistent_term so get_conn/1 avoids a
  # GenServer.call per query. Only meaningful for named connections.
  defp cache_conn(%__MODULE__{} = state) do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) ->
        :persistent_term.put(persistent_key(name), state)

      _ ->
        :ok
    end

    state
  end

  defp erase_cached_conn do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) ->
        :persistent_term.erase(persistent_key(name))

      _ ->
        :ok
    end

    :ok
  end

  @doc "Returns the connection struct by name (local or global)."
  @spec get_conn(module() | atom()) :: t() | nil
  def get_conn(name \\ __MODULE__) do
    case name do
      name when is_atom(name) -> cached_conn(name)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # Fast path: read from :persistent_term, avoiding a GenServer.call
  # per query. Fall back to the GenServer when the cache is missing
  # or the process is no longer alive.
  defp cached_conn(name) do
    case :persistent_term.get(persistent_key(name), :missing) do
      %__MODULE__{} = conn -> cached_conn(name, conn)
      _ -> do_get_conn(nil, name)
    end
  end

  defp cached_conn(name, conn) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid == conn.conn ->
        if Process.alive?(pid), do: conn, else: do_get_conn(pid, name)

      _ ->
        do_get_conn(nil, name)
    end
  end

  defp do_get_conn(pid, name) do
    pid = pid || whereis_pid(name)

    case pid && Process.alive?(pid) do
      true ->
        case GenServer.call(pid, :get_conn_struct, 5_000) do
          %__MODULE__{} = state -> cache_conn(state)
          other -> other
        end

      _ ->
        nil
    end
  end

  defp whereis_pid(name) do
    case Process.whereis(name) do
      nil ->
        case :global.whereis_name(name) do
          :undefined -> nil
          pid -> pid
        end

      pid ->
        pid
    end
  end

  @doc """
  Executes a simple or prepared query.

  Automatically types simple query values for Xandra 0.19.x compatibility.
  Xandra requires typed `{type_string, value}` tuples for simple query parameters,
  so we wrap raw Elixir values in their appropriate CQL type annotations.
  """
  @spec query(t() | module(), String.t(), list(), keyword()) :: {:ok, term()} | {:error, term()}
  def query(conn_or_name, query, params, opts \\ [])

  def query(
        %__MODULE__{conn: conn, cluster?: cluster?} = conn_struct,
        query,
        params,
        opts
      ) do
    params = simple_query_params(query, params)

    case Keyword.pop(opts, :keyspace) do
      {nil, opts} ->
        execute_module(cluster?).execute(conn, query, params, opts)

      {keyspace, opts} ->
        validate_keyspace!(keyspace)

        if skip_use?(conn_struct, keyspace, query) do
          # The connection's session is already on the requested keyspace and
          # the statement uses fully-qualified `keyspace.table` names, so the
          # extra `USE` round-trip adds no correctness — only latency.
          execute_module(cluster?).execute(conn, query, params, opts)
        else
          # Try USE first, but if it fails (e.g. keyspace doesn't exist yet),
          # still attempt the actual statement. Statements like CREATE KEYSPACE
          # don't require keyspace context; if the statement itself needs a
          # keyspace, it will fail with its own descriptive error.
          case execute_module(cluster?).execute(
                 conn,
                 "USE #{AshScylla.Identifier.quote_name(keyspace)}",
                 []
               ) do
            {:ok, _} ->
              execute_module(cluster?).execute(conn, query, params, opts)

            {:error, _} ->
              execute_module(cluster?).execute(conn, query, params, opts)
          end
        end
    end
  end

  @doc false
  def query(name, query, params, opts) when is_atom(name) do
    case get_conn(name) do
      nil ->
        {:error, :not_connected}

      %__MODULE__{} = conn ->
        request_keyspace = Keyword.get(opts, :keyspace)

        case request_keyspace do
          keyspace when is_binary(keyspace) and keyspace != conn.keyspace ->
            case GenServer.call(name, {:set_keyspace, keyspace}, 5_000) do
              {:ok, :set} -> query(name, query, params, Keyword.delete(opts, :keyspace))
              {:error, reason} -> {:error, reason}
            end

          _ ->
            ensure_keyspace!(conn, name)

            # Re-fetch after ensure_keyspace!/2 because the GenServer may have
            # updated keyspace_used. Always pass the configured keyspace to the
            # struct clause so it issues USE immediately before the statement.
            # This is required for cluster pools, where session state is not
            # shared by every pooled connection.
            updated_conn = get_conn(name) || conn
            opts = put_connection_keyspace(opts, updated_conn.keyspace)

            query(updated_conn, query, params, opts)
            # NOTE: the struct clause skips the USE round-trip when the
            # statement already uses qualified `keyspace.table` names.
        end
    end
  end

  # Xandra 0.19+ requires typed `{type, value}` tuples for *simple* queries,
  # but prepared statements carry their own column specs and expect raw values.
  defp simple_query_params(%Xandra.Prepared{}, params), do: params
  defp simple_query_params(_query, params), do: typed_params(params)

  @doc """
  Converts raw Elixir values to typed Xandra params.

  Xandra 0.19.x requires simple query values to be `{type_string, value}` tuples.
  This function infers the CQL type from the Elixir type.
  """
  @spec typed_params(list()) :: list()
  def typed_params(params) when is_list(params) do
    Enum.map(params, &type_value/1)
  end

  def typed_params(params), do: params

  defp type_value({type_str, _value} = typed) when is_binary(type_str), do: typed
  defp type_value(%MapSet{} = value), do: {"set<text>", value}
  defp type_value(%_{} = struct), do: type_struct(struct)
  defp type_value(value) when is_binary(value), do: {"text", value}

  defp type_value(value) when is_integer(value), do: {"bigint", value}
  defp type_value(value) when is_float(value), do: {"double", value}
  defp type_value(true), do: {"boolean", true}
  defp type_value(false), do: {"boolean", false}
  defp type_value(nil), do: nil
  defp type_value(value) when is_list(value), do: {"list<text>", value}
  defp type_value(value) when is_map(value), do: {"map<text, text>", value}
  defp type_value(value), do: {"text", to_string(value)}

  defp type_struct(%DateTime{} = dt), do: {"timestamp", dt}
  defp type_struct(%Date{} = d), do: {"date", d}
  defp type_struct(%Time{} = t), do: {"time", t}
  defp type_struct(%Decimal{} = d), do: {"decimal", d}
  defp type_struct(other), do: {"text", to_string(other)}

  @doc """
  Executes a CQL query and drains **all** result pages.

  Regular `query/4` returns a single `%Xandra.Page{}`; result sets larger than
  one page (server default ~5000 rows) are silently truncated unless callers
  follow `paging_state` themselves. `query_all/4` follows every page and
  returns the accumulated rows as a plain map:

      {:ok, %{rows: rows, columns: columns}} | {:error, reason}

  `:columns` carries the column metadata of the first page, so a caller that
  needs to map positional row values onto column names does not have to issue
  a second query for it.

  Intended for bounded reads that must observe complete result sets, such as
  inverted-index posting-list lookups and the Ash read path.

  ## Options

  - `:max_rows` — stop draining once this many rows have been collected. The
    remaining pages are not requested, so a read with a `LIMIT` does not
    pull the whole partition over the wire.
  """
  @spec query_all(t() | module(), String.t(), list(), keyword()) ::
          {:ok, %{rows: list(), columns: list() | nil}} | {:error, term()}
  def query_all(conn_or_name, cql, params, opts \\ [])

  def query_all(%__MODULE__{} = conn_struct, cql, params, opts) do
    {max_rows, opts} = Keyword.pop(opts, :max_rows)

    case query(conn_struct, cql, params, opts) do
      {:ok, %Xandra.Page{content: content, paging_state: nil, columns: columns}} ->
        {:ok, %{rows: List.wrap(content), columns: columns}}

      {:ok, %Xandra.Page{} = page} ->
        drain_pages(
          conn_struct.conn,
          conn_struct.cluster?,
          cql,
          simple_query_params(cql, params),
          opts,
          %{
            rows_acc: List.wrap(page.content),
            paging_state: page.paging_state,
            columns: page.columns,
            max_rows: max_rows
          }
        )

      {:error, _} = error ->
        error
    end
  end

  def query_all(name, cql, params, opts) when is_atom(name) do
    case get_conn(name) do
      nil ->
        {:error, :not_connected}

      %__MODULE__{} = conn ->
        # The keyspace handling mirrors `query/4`: a statement issued for a
        # keyspace other than the connection's own is bound to that keyspace
        # first, so the two paths cannot disagree about which keyspace a
        # statement runs against.
        request_keyspace = Keyword.get(opts, :keyspace)

        case request_keyspace do
          keyspace when is_binary(keyspace) and keyspace != conn.keyspace ->
            case GenServer.call(name, {:set_keyspace, keyspace}, 5_000) do
              {:ok, :set} -> query_all(name, cql, params, Keyword.delete(opts, :keyspace))
              {:error, reason} -> {:error, reason}
            end

          _ ->
            ensure_keyspace!(conn, name)
            updated_conn = get_conn(name) || conn
            opts = put_connection_keyspace(opts, updated_conn.keyspace)

            query_all(updated_conn, cql, params, opts)
        end
    end
  end

  # Accumulates rows in reverse so each page is prepended in O(1) and the
  # final result is reversed once, instead of `acc ++ page` per page (quadratic).
  defp drain_pages(conn, cluster?, cql, params, opts, acc) do
    %{rows_acc: rows_acc, paging_state: paging_state, columns: columns, max_rows: max_rows} = acc

    if reached_max_rows?(rows_acc, max_rows) do
      {:ok, %{rows: Enum.reverse(rows_acc), columns: columns}}
    else
      execute_opts = Keyword.put(opts, :paging_state, paging_state)

      case execute_module(cluster?).execute(conn, cql, params, execute_opts) do
        {:ok, %Xandra.Page{content: content, paging_state: nil}} ->
          {:ok, %{rows: Enum.reverse(rows_acc, List.wrap(content)), columns: columns}}

        {:ok, %Xandra.Page{content: content, paging_state: next}} ->
          drain_pages(
            conn,
            cluster?,
            cql,
            params,
            opts,
            %{
              acc
              | rows_acc: Enum.reverse(List.wrap(content), rows_acc),
                paging_state: next
            }
          )

        {:error, _} = error ->
          error
      end
    end
  end

  defp reached_max_rows?(_rows_acc, nil), do: false
  defp reached_max_rows?(rows_acc, max_rows), do: length(rows_acc) >= max_rows

  @doc "Executes a simple or prepared query, raising on error."
  @spec query!(t() | module(), String.t(), list(), keyword()) :: term() | no_return()
  def query!(conn_or_name, query, params, opts \\ [])

  def query!(
        %__MODULE__{conn: conn, cluster?: cluster?} = conn_struct,
        query,
        params,
        opts
      ) do
    params = simple_query_params(query, params)

    case Keyword.pop(opts, :keyspace) do
      {nil, opts} ->
        execute_module(cluster?).execute!(conn, query, params, opts)

      {keyspace, opts} ->
        validate_keyspace!(keyspace)

        if skip_use?(conn_struct, keyspace, query) do
          # See query/4 struct clause: skip the redundant USE round-trip when
          # the session is already on the keyspace and the statement is fully
          # qualified.
          execute_module(cluster?).execute!(conn, query, params, opts)
        else
          case execute_module(cluster?).execute(
                 conn,
                 "USE #{AshScylla.Identifier.quote_name(keyspace)}",
                 []
               ) do
            {:ok, _} ->
              execute_module(cluster?).execute!(conn, query, params, opts)

            {:error, _} ->
              execute_module(cluster?).execute!(conn, query, params, opts)
          end
        end
    end
  end

  def query!(name, query, params, opts) when is_atom(name) do
    case get_conn(name) do
      nil ->
        raise "No AshScylla connection found for #{inspect(name)}"

      %__MODULE__{} = conn ->
        request_keyspace = Keyword.get(opts, :keyspace)

        case request_keyspace do
          keyspace when is_binary(keyspace) and keyspace != conn.keyspace ->
            case GenServer.call(name, {:set_keyspace, keyspace}, 5_000) do
              {:ok, :set} -> query!(name, query, params, Keyword.delete(opts, :keyspace))
              {:error, reason} -> raise Xandra.Error, reason: reason
            end

          _ ->
            ensure_keyspace!(conn, name)
            updated_conn = get_conn(name) || conn
            opts = put_connection_keyspace(opts, updated_conn.keyspace)

            query!(updated_conn, query, params, opts)
        end
    end
  end

  @doc "Prepares a CQL statement."
  @spec prepare(t() | module(), String.t(), keyword()) ::
          {:ok, Xandra.Prepared.t()} | {:error, term()}
  def prepare(conn_or_name, query, opts \\ [])

  def prepare(%__MODULE__{conn: conn, cluster?: cluster?}, query, opts) do
    prepare_module(cluster?).prepare(conn, query, opts)
  end

  def prepare(name, query, opts) when is_atom(name) do
    case get_conn(name) do
      nil ->
        {:error, :not_connected}

      conn ->
        ensure_keyspace!(conn, name)
        prepare(conn, query, opts)
    end
  end

  # Skips the redundant `USE keyspace` round-trip only when we can be sure the
  # session is already on the requested keyspace (it matches the connection's
  # configured keyspace and the keyspace was successfully applied) AND the
  # statement already references a fully-qualified `keyspace.table` name.
  # When in doubt, we keep issuing `USE` (the previous behavior).
  defp skip_use?(%__MODULE__{keyspace: keyspace, keyspace_used: true}, keyspace, query)
       when is_binary(keyspace) do
    statement = statement_text(query)

    is_binary(statement) and :nomatch != :binary.match(statement, keyspace <> ".")
  end

  defp skip_use?(_, _, _), do: false

  # Prepared statements store the CQL text in their `statement` field; anything
  # else (e.g. batches) cannot be inspected, so the USE round-trip is kept.
  defp statement_text(%Xandra.Prepared{statement: statement}) when is_binary(statement),
    do: statement

  defp statement_text(statement) when is_binary(statement), do: statement
  defp statement_text(_), do: nil

  @doc "Prepares a CQL statement, raising on error."
  @spec prepare!(t() | module(), String.t(), keyword()) :: Xandra.Prepared.t() | no_return()
  def prepare!(conn_or_name, query, opts \\ [])

  def prepare!(%__MODULE__{conn: conn, cluster?: cluster?}, query, opts) do
    prepare_module(cluster?).prepare!(conn, query, opts)
  end

  def prepare!(name, query, opts) when is_atom(name) do
    case get_conn(name) do
      nil ->
        raise "No AshScylla connection found for #{inspect(name)}"

      conn ->
        ensure_keyspace!(conn, name)
        prepare!(conn, query, opts)
    end
  end

  @doc "Ensures the keyspace is selected. Retries USE if not yet applied."
  def ensure_keyspace!(conn, name) when is_atom(name) do
    if conn.keyspace != nil and not conn.keyspace_used do
      GenServer.call(name, :ensure_keyspace, 5_000)
    end

    conn
  end

  def ensure_keyspace!(conn, _name) do
    conn
  end

  defp put_connection_keyspace(opts, keyspace) when is_binary(keyspace) do
    Keyword.put(opts, :keyspace, keyspace)
  end

  defp put_connection_keyspace(opts, _keyspace), do: opts

  @doc false
  @spec validate_keyspace!(String.t()) :: :ok | no_return()
  def validate_keyspace!(keyspace) do
    _ = AshScylla.Identifier.validate_keyspace!(keyspace)
    :ok
  end

  @doc """
  Sets the keyspace to use. Useful when the keyspace is created after connection start.
  Returns `{:ok, :set}` or `{:error, reason}`.
  """
  @spec set_keyspace(atom(), String.t()) :: {:ok, :set} | {:error, term()}
  def set_keyspace(name, keyspace) when is_atom(name) do
    GenServer.call(name, {:set_keyspace, keyspace}, 5_000)
  end

  @doc """
  Releases the keyspace session binding for a named connection.

  Switches the connection's default keyspace to `system` so that the next
  DROP KEYSPACE is not blocked by an active `USE <keyspace>` session on this
  connection. ScyllaDB defers/blocks the drop while another connection holds
  a session on that keyspace. Returns `:ok` if there was no active session
  or the release succeeded, `{:error, reason}` otherwise.
  """
  @spec release_session(atom()) :: :ok | {:error, term()}
  def release_session(name) when is_atom(name) do
    case get_conn(name) do
      nil ->
        :ok

      %__MODULE__{keyspace_used: false} ->
        :ok

      %__MODULE__{} ->
        GenServer.call(name, :release_keyspace, 5_000)
    end
  end

  @doc """
  Reconnects to the keyspace. Useful after the keyspace has been created.
  Returns `{:ok, :set}` or `{:error, reason}`.
  """
  @spec reconnect_keyspace(atom()) :: {:ok, :set} | {:error, term()}
  def reconnect_keyspace(name) when is_atom(name) do
    GenServer.call(name, :ensure_keyspace, 5_000)
  end

  @doc "Stops the connection."
  @spec stop(t() | module()) :: :ok
  def stop(%__MODULE__{conn: conn, cluster?: cluster?}) do
    stop_module(cluster?).stop(conn)
  end

  def stop(name) when is_atom(name) do
    case get_conn(name) do
      nil ->
        :ok

      _conn ->
        try do
          GenServer.stop(name)
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
    end
  end

  # Server callbacks

  @impl GenServer
  def init(opts) do
    keyspace = Keyword.get(opts, :keyspace)
    nodes = Keyword.get(opts, :nodes, ["127.0.0.1:9042"])

    parsed_nodes = Enum.map(nodes, &parse_node/1)
    nodes_as_strings = convert_nodes_to_strings(nodes)

    xandra_opts = build_xandra_opts(opts, nodes_as_strings)

    {start_fun, connect_opts, cluster?} =
      determine_start_config(nodes, parsed_nodes, nodes_as_strings, xandra_opts, keyspace)

    Logger.debug(fn ->
      "AshScylla: Starting #{if(cluster?, do: "cluster", else: "single-node")} connection to #{inspect(nodes_as_strings)}"
    end)

    connect_and_apply_keyspace(start_fun, connect_opts, cluster?, keyspace, nodes_as_strings)
  end

  # Converts node formats (tuples or strings) to "host:port" strings for Xandra.
  defp convert_nodes_to_strings(nodes) do
    Enum.map(nodes, fn
      {host, port} when is_binary(host) and is_integer(port) -> "#{host}:#{port}"
      node when is_binary(node) -> node
      node -> to_string(node)
    end)
  end

  # Determines whether to use Xandra.Cluster or Xandra single-node, and builds the
  # appropriate start function and connection options.
  defp determine_start_config(nodes, parsed_nodes, nodes_as_strings, xandra_opts, _keyspace) do
    if length(nodes) > 1 do
      determine_cluster_config(parsed_nodes, nodes_as_strings, xandra_opts)
    else
      determine_single_node_config(xandra_opts)
    end
  end

  defp determine_cluster_config(parsed_nodes, nodes_as_strings, xandra_opts) do
    ports = Enum.map(parsed_nodes, &elem(&1, 1))

    if length(Enum.uniq(ports)) == 1 do
      # All nodes share the same port — safe to use Xandra.Cluster.
      xandra_opts =
        configure_autodiscovered_port(parsed_nodes, xandra_opts)
        |> ensure_sync_connect()

      Logger.debug(fn ->
        "AshScylla: Using Xandra.Cluster with autodiscovered port #{autodiscovered_port(parsed_nodes)}"
      end)

      {&Xandra.Cluster.start_link/1, xandra_opts, true}
    else
      # Nodes have different ports — Xandra.Cluster can't handle this.
      Logger.warning(
        "AshScylla: Nodes have different ports (#{inspect(ports)}). " <>
          "Xandra.Cluster requires all nodes to share the same port. " <>
          "Falling back to single-node connection to #{inspect(hd(nodes_as_strings))}."
      )

      xandra_opts = Keyword.put(xandra_opts, :nodes, [hd(nodes_as_strings)])
      {&Xandra.start_link/1, Keyword.delete(xandra_opts, :pool_size), false}
    end
  end

  defp determine_single_node_config(xandra_opts) do
    Logger.debug(fn -> "AshScylla: Using single-node Xandra connection" end)
    {&Xandra.start_link/1, Keyword.delete(xandra_opts, :pool_size), false}
  end

  defp configure_autodiscovered_port(parsed_nodes, xandra_opts) do
    if Keyword.has_key?(xandra_opts, :autodiscovered_nodes_port) do
      xandra_opts
    else
      case parsed_nodes do
        [{_host, port} | _] when is_integer(port) ->
          Keyword.put(xandra_opts, :autodiscovered_nodes_port, port)

        _ ->
          xandra_opts
      end
    end
  end

  defp ensure_sync_connect(xandra_opts) do
    if Keyword.has_key?(xandra_opts, :sync_connect) do
      xandra_opts
    else
      Keyword.put(xandra_opts, :sync_connect, 5_000)
    end
  end

  defp autodiscovered_port(parsed_nodes) do
    case parsed_nodes do
      [{_host, port} | _] when is_integer(port) -> port
      _ -> "unknown"
    end
  end

  # Connects to ScyllaDB without keyspace first, then applies keyspace best-effort.
  # Returns GenServer init result.
  defp connect_and_apply_keyspace(start_fun, xandra_opts, cluster?, keyspace, nodes) do
    # Connect WITHOUT the keyspace first. Xandra 0.19.x applies `USE keyspace`
    # to every pooled connection at connect time and *raises* (asynchronously,
    # inside the spawned worker process) when the keyspace doesn't exist yet.
    # That async crash kills this GenServer via the process link and tears down
    # the whole app before any migration can run. By connecting bare and
    # applying the keyspace best-effort afterwards, the connection comes up even
    # when the keyspace is absent; `query/4` re-issues `USE keyspace` before each
    # statement, so correctness is preserved.
    connect_opts = Keyword.delete(xandra_opts, :keyspace)

    try do
      start_fun.(connect_opts)
    rescue
      # Xandra 0.19.x can also raise synchronously in some code paths; convert
      # that to {:error, reason} so we stop cleanly instead of crashing.
      e in [MatchError, Xandra.Error] ->
        {:error, Exception.message(e)}
    end
    |> case do
      {:ok, conn} ->
        Logger.debug(fn -> "AshScylla: Xandra connection established to #{inspect(nodes)}" end)
        keyspace_used? = apply_keyspace(conn, cluster?, nodes, keyspace)

        {:ok,
         cache_conn(%__MODULE__{
           conn: conn,
           keyspace: keyspace,
           nodes: nodes,
           keyspace_used: keyspace_used?,
           cluster?: cluster?
         })}

      {:error, reason} ->
        Logger.error("AshScylla: Failed to connect to #{inspect(nodes)}: #{reason}")
        {:stop, reason}
    end
  end

  # Builds the option list passed to Xandra.start_link / Xandra.Cluster.start_link.
  # `:keyspace` is forwarded so Xandra applies `USE keyspace` to every pooled
  # connection at connect time (essential for Xandra.Cluster, where a manual
  # `USE` only affects a single connection in the pool). `:pool_size` is forwarded
  # so callers can size the connection pool (only meaningful for Xandra.Cluster).
  @doc false
  @spec build_xandra_opts(keyword(), [String.t()]) :: keyword()
  def build_xandra_opts(opts, nodes_as_strings) do
    Keyword.take(opts, [
      :connect_timeout,
      :authentication,
      :compressor,
      :encryption,
      :protocol_version,
      :transport_options,
      :backoff_min,
      :backoff_max,
      :backoff_type,
      :keyspace,
      :pool_size
    ])
    # Xandra rejects a `nil` keyspace (it must be a string), so drop it when
    # absent. This lets callers (e.g. Migrator.run/3) start a connection
    # without a keyspace and apply it per-query instead.
    |> drop_nil_keyspace()
    |> Keyword.put(:nodes, nodes_as_strings)
  end

  defp drop_nil_keyspace(taken) do
    if Keyword.get(taken, :keyspace) == nil do
      Keyword.delete(taken, :keyspace)
    else
      taken
    end
  end

  # Applies `USE keyspace` on the connection. Returns whether the keyspace is now
  # active. Tolerates a missing keyspace (first-time setup) so the connection can
  # still be established.
  @spec apply_keyspace(term(), boolean(), [String.t()], String.t() | nil) :: boolean()
  defp apply_keyspace(_conn, _cluster?, _nodes, nil), do: true

  defp apply_keyspace(conn, cluster?, nodes, keyspace) do
    # Validate keyspace name before use (defense-in-depth)
    validate_keyspace!(keyspace)

    case execute_module(cluster?).execute(
           conn,
           "USE #{AshScylla.Identifier.quote_name(keyspace)}",
           []
         ) do
      {:ok, _} ->
        Logger.info(
          "AshScylla: Connected to ScyllaDB at #{inspect(nodes)}, keyspace: #{keyspace}"
        )

        true

      {:error, reason} ->
        Logger.warning(
          "AshScylla: Connected to ScyllaDB at #{inspect(nodes)} but keyspace '#{keyspace}' not available: #{inspect(reason)}. " <>
            "This is expected before keyspace creation. Will retry on first query."
        )

        false
    end
  rescue
    ArgumentError ->
      Logger.warning("AshScylla: Invalid keyspace name: #{inspect(keyspace)}, skipping USE")

      false
  end

  @impl GenServer
  def handle_call(:get_conn_struct, _from, state) do
    {:reply, state, state}
  end

  @impl GenServer
  def handle_call(:release_keyspace, _from, %__MODULE__{keyspace: nil} = state) do
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call(
        :release_keyspace,
        _from,
        %__MODULE__{conn: conn, keyspace: keyspace, cluster?: cluster?} = state
      ) do
    # Switch to the system keyspace to release the current keyspace binding,
    # so that a subsequent DROP KEYSPACE is not blocked by this connection's
    # active USE <keyspace> session.
    case execute_module(cluster?).execute(
           conn,
           "USE system",
           []
         ) do
      {:ok, _} ->
        Logger.info("AshScylla: Released keyspace '#{keyspace}' (switched to system)")
        {:reply, :ok, cache_conn(%{state | keyspace_used: false})}

      {:error, reason} ->
        Logger.warning("AshScylla: Failed to release keyspace '#{keyspace}': #{inspect(reason)}")

        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_call(:ensure_keyspace, _from, %__MODULE__{keyspace: nil} = state) do
    {:reply, {:error, :no_keyspace_configured}, state}
  end

  @impl GenServer
  def handle_call(
        :ensure_keyspace,
        _from,
        %__MODULE__{conn: conn, keyspace: keyspace, cluster?: cluster?} = state
      ) do
    case validated_keyspace(keyspace) do
      {:error, :invalid_keyspace} = error ->
        {:reply, error, state}

      :ok ->
        case execute_module(cluster?).execute(
               conn,
               "USE #{AshScylla.Identifier.quote_name(keyspace)}",
               []
             ) do
          {:ok, _} ->
            Logger.info("AshScylla: Keyspace '#{keyspace}' is now active")
            {:reply, {:ok, :set}, cache_conn(%{state | keyspace_used: true})}

          {:error, reason} ->
            Logger.warning("AshScylla: Failed to set keyspace '#{keyspace}': #{inspect(reason)}")
            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl GenServer
  def handle_call(
        {:set_keyspace, new_keyspace},
        _from,
        %__MODULE__{conn: conn, cluster?: cluster?} = state
      ) do
    case validated_keyspace(new_keyspace) do
      {:error, :invalid_keyspace} = error ->
        {:reply, error, state}

      :ok ->
        case execute_module(cluster?).execute(
               conn,
               "USE #{AshScylla.Identifier.quote_name(new_keyspace)}",
               []
             ) do
          {:ok, _} ->
            Logger.info("AshScylla: Keyspace set to '#{new_keyspace}'")

            {:reply, {:ok, :set},
             cache_conn(%{state | keyspace: new_keyspace, keyspace_used: true})}

          {:error, reason} ->
            Logger.warning(
              "AshScylla: Failed to set keyspace '#{new_keyspace}': #{inspect(reason)}"
            )

            {:reply, {:error, reason}, state}
        end
    end
  end

  # Validates a keyspace name for USE handling, converting ArgumentError into a
  # reply-friendly error tuple.
  defp validated_keyspace(keyspace) do
    validate_keyspace!(keyspace)
    :ok
  rescue
    ArgumentError -> {:error, :invalid_keyspace}
  end

  @doc false
  # Dispatches to Xandra or Xandra.Cluster based on connection type.
  def execute_module(true), do: Xandra.Cluster
  def execute_module(_), do: Xandra

  @doc false
  def prepare_module(true), do: Xandra.Cluster
  def prepare_module(_), do: Xandra

  @doc false
  def stop_module(true), do: Xandra.Cluster
  def stop_module(_), do: Xandra

  @impl GenServer
  def terminate(_reason, %__MODULE__{conn: conn, cluster?: cluster?}) do
    # Ensure the underlying Xandra connection is actually closed so any active
    # `USE <keyspace>` session is released. ScyllaDB defers/blocks DROP KEYSPACE
    # while another connection holds a session on that keyspace, so leaving the
    # socket open (e.g. on an async GenServer stop) can prevent a subsequent
    # drop from taking effect.
    try do
      stop_module(cluster?).stop(conn)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    erase_cached_conn()
    :ok
  end

  # Parses a node string like "127.0.0.1:9042" or "host:port" into {host, port}.
  # Returns {host, nil} if no port is specified.
  defp parse_node(node) when is_binary(node) do
    case String.split(node, ":", parts: 2) do
      [host, port_str] ->
        case Integer.parse(port_str) do
          {port, ""} -> {host, port}
          _ -> {host, nil}
        end

      [host] ->
        {host, nil}
    end
  end

  defp parse_node({host, port}) when is_binary(host) and is_integer(port) do
    {host, port}
  end

  defp parse_node(node), do: {to_string(node), nil}
end
