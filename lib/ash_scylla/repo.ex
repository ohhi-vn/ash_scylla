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
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule AshScylla.Repo do
  @moduledoc """
  Configuration module for AshScylla using direct Xandra connections.

  ## Usage

      defmodule MyApp.Repo do
        use AshScylla.Repo,
          otp_app: :my_app
      end

  Then configure it in config/config.exs:

      config :my_app, MyApp.Repo,
        nodes: ["127.0.0.1:9042"],
        keyspace: "my_app_dev"

  ## Adding to your supervision tree

      children = [
        MyApp.Repo,
        # ...
      ]

  ## Options

  - `:nodes` - List of ScyllaDB/Cassandra nodes to connect to
  - `:keyspace` - The keyspace to use
  - `:connect_timeout` - TCP connection timeout in ms (default: 5000)
  - `:disable_lwt?` - Disable lightweight transactions even when resource config enables them (default: false)
  - `:disable_atomic_actions?` - Disable atomic action support (default: false)
  - `:installed_extensions` - List of installed ScyllaDB extensions (e.g. `[:lwt]`)
  - `:search_enabled` - Include the search engine tables in migration generation and maintenance (default: false)
  """

  @type config :: keyword()

  defmacro __using__(opts) do
    otp_app = Keyword.get(opts, :otp_app)

    quote do
      @otp_app unquote(otp_app)
      @behaviour AshScylla.Repo

      unquote(connection_api())
      unquote(keyspace_api())
      unquote(config_api())
    end
  end

  # Connection handle and CQL execution wrappers.
  defp connection_api do
    quote location: :keep do
      @doc false
      @impl AshScylla.Repo
      def child_spec(opts) do
        AshScylla.Connection.child_spec(
          [name: __MODULE__] ++ AshScylla.Repo.config_to_conn_opts(__MODULE__)
        )
      end

      @doc "Returns the configured keyspace."
      @impl AshScylla.Repo
      @spec keyspace() :: String.t() | nil
      def keyspace do
        config = __MODULE__.config()
        Keyword.get(config, :keyspace)
      end

      @doc "Returns the configured nodes."
      @impl AshScylla.Repo
      @spec nodes() :: [String.t()]
      def nodes do
        config = __MODULE__.config()
        Keyword.get(config, :nodes, ["127.0.0.1:9042"])
      end

      @doc "Returns the connection struct."
      @impl AshScylla.Repo
      @spec connection() :: AshScylla.Connection.t() | nil
      def connection do
        AshScylla.Connection.get_conn(__MODULE__)
      end

      @doc "Executes a CQL query."
      @impl AshScylla.Repo
      @spec query(String.t(), list(), keyword()) :: {:ok, term()} | {:error, term()}
      def query(cql, params, opts \\ []) do
        AshScylla.Connection.query(__MODULE__, cql, params, opts)
      end

      @doc "Executes a CQL query, raising on error."
      @impl AshScylla.Repo
      @spec query!(String.t(), list(), keyword()) :: term() | no_return()
      def query!(cql, params, opts \\ []) do
        AshScylla.Connection.query!(__MODULE__, cql, params, opts)
      end

      @doc """
      Executes a CQL query and drains all result pages.

      Unlike `query/3`, which returns a single `%Xandra.Page{}` (large result
      sets are truncated at one page), `query_all/3` follows every page and
      returns `{:ok, %{rows: rows, columns: columns}}` with the complete
      result set.
      """
      @impl AshScylla.Repo
      @spec query_all(String.t(), list(), keyword()) ::
              {:ok, %{rows: list(), columns: list() | nil}} | {:error, term()}
      def query_all(cql, params, opts \\ []) do
        AshScylla.Connection.query_all(__MODULE__, cql, params, opts)
      end

      @doc "Prepares a CQL statement."
      @impl AshScylla.Repo
      @spec prepare(String.t(), keyword()) :: {:ok, Xandra.Prepared.t()} | {:error, term()}
      def prepare(cql, opts \\ []) do
        AshScylla.Connection.prepare(__MODULE__, cql, opts)
      end

      @doc "Prepares a CQL statement, raising on error."
      @impl AshScylla.Repo
      @spec prepare!(String.t(), keyword()) :: Xandra.Prepared.t() | no_return()
      def prepare!(cql, opts \\ []) do
        AshScylla.Connection.prepare!(__MODULE__, cql, opts)
      end
    end
  end

  # Keyspace creation and teardown.
  defp keyspace_api do
    quote location: :keep do
      @doc "Creates the keyspace if it doesn't exist."
      @impl AshScylla.Repo
      @spec create_keyspace(String.t() | nil, keyword()) :: {:ok, term()} | {:error, term()}
      def create_keyspace(keyspace_name \\ nil, opts \\ []) do
        keyspace = keyspace_name || keyspace()
        validate_keyspace!(keyspace)

        replication = build_replication_clause(opts)

        # Start a temporary connection without keyspace to create it
        temp_name = :"#{__MODULE__}_temp_#{:erlang.unique_integer([:positive])}"
        nodes = nodes()

        conn_opts = [
          name: temp_name,
          nodes: nodes
        ]

        with {:ok, _} <- AshScylla.Connection.start_link(conn_opts) do
          quoted_keyspace = AshScylla.Identifier.quote_name(keyspace)

          query = """
          CREATE KEYSPACE IF NOT EXISTS #{quoted_keyspace}
          WITH REPLICATION = #{replication}
          """

          result = AshScylla.Connection.query(temp_name, query, [], consistency: :quorum)
          AshScylla.Connection.stop(temp_name)
          result
        end
      end

      @doc false
      @spec build_replication_clause(keyword()) :: String.t()
      def build_replication_clause(opts) do
        case Keyword.get(opts, :strategy, :network_topology) do
          :simple ->
            factor = Keyword.get(opts, :replication_factor, 1)
            "{'class': 'SimpleStrategy', 'replication_factor': #{factor}}"

          :network_topology ->
            "{'class': 'NetworkTopologyStrategy', #{topology_clause(opts)}}"
        end
      end

      # Default to a single datacenter with replication factor 1 when no
      # topologies are configured. This is required for ScyllaDB 6.x+ which
      # uses tablet replication by default and does not support SimpleStrategy.
      defp topology_clause(opts) do
        topologies = Keyword.get(opts, :topologies, [])

        if topologies == [] do
          factor = Keyword.get(opts, :replication_factor, 1)
          "'replication_factor': #{factor}"
        else
          Enum.map_join(topologies, ", ", fn {dc, count} ->
            dc_str = to_string(dc) |> AshScylla.Identifier.sanitize!()
            "'#{dc_str}': #{count}"
          end)
        end
      end

      @doc "Drops the keyspace if it doesn't exist."
      @impl AshScylla.Repo
      @spec drop_keyspace(String.t() | nil) :: {:ok, term()} | {:error, term()}
      def drop_keyspace(keyspace_name \\ nil) do
        keyspace = keyspace_name || keyspace()
        validate_keyspace!(keyspace)

        query = "DROP KEYSPACE IF EXISTS #{keyspace}"
        __MODULE__.query(query, [], consistency: :quorum)
      end

      defp validate_keyspace!(keyspace) do
        AshScylla.Identifier.validate_keyspace!(keyspace)
        :ok
      end
    end
  end

  # Feature flags and application config lookup.
  defp config_api do
    quote location: :keep do
      @doc "Returns whether LWT operations are disabled for this repo."
      @impl AshScylla.Repo
      @spec disable_lwt?() :: boolean()
      def disable_lwt? do
        config = __MODULE__.config()
        Keyword.get(config, :disable_lwt?, false)
      end

      @doc "Returns whether atomic actions are disabled for this repo."
      @impl AshScylla.Repo
      @spec disable_atomic_actions?() :: boolean()
      def disable_atomic_actions? do
        config = __MODULE__.config()
        Keyword.get(config, :disable_atomic_actions?, false)
      end

      @doc "Returns installed ScyllaDB extensions for this repo."
      @impl AshScylla.Repo
      @spec installed_extensions() :: [atom()]
      def installed_extensions do
        config = __MODULE__.config()
        Keyword.get(config, :installed_extensions, [])
      end

      @doc "Returns whether the search engine schema is managed for this repo."
      @impl AshScylla.Repo
      @spec search_enabled?() :: boolean()
      def search_enabled? do
        config = __MODULE__.config()
        Keyword.get(config, :search_enabled, false) == true
      end

      @doc "Returns the full repo config."
      @impl AshScylla.Repo
      @spec config() :: keyword()
      def config do
        case Application.get_env(@otp_app, __MODULE__) do
          nil -> []
          config when is_list(config) -> config
        end
      end

      defoverridable config: 0
    end
  end

  @callback config() :: keyword()
  @callback keyspace() :: String.t() | nil
  @callback nodes() :: [String.t()]
  @callback connection() :: AshScylla.Connection.t() | nil
  @callback query(String.t(), list(), keyword()) :: {:ok, term()} | {:error, term()}
  @callback query!(String.t(), list(), keyword()) :: term() | no_return()
  @callback query_all(String.t(), list(), keyword()) ::
              {:ok, %{rows: list(), columns: list() | nil}} | {:error, term()}
  @callback prepare(String.t(), keyword()) :: {:ok, Xandra.Prepared.t()} | {:error, term()}
  @callback prepare!(String.t(), keyword()) :: Xandra.Prepared.t() | no_return()
  @callback create_keyspace(String.t() | nil, keyword()) :: {:ok, term()} | {:error, term()}
  @callback drop_keyspace(String.t() | nil) :: {:ok, term()} | {:error, term()}
  @callback child_spec(keyword()) :: Supervisor.child_spec()
  @callback disable_lwt?() :: boolean()
  @callback disable_atomic_actions?() :: boolean()
  @callback installed_extensions() :: [atom()]
  @callback search_enabled?() :: boolean()

  @doc "Converts repo config to Xandra connection options."
  @spec config_to_conn_opts(module()) :: keyword()
  def config_to_conn_opts(repo_module) do
    config = repo_module.config()

    [
      nodes: Keyword.get(config, :nodes, ["127.0.0.1:9042"]),
      keyspace: Keyword.get(config, :keyspace),
      connect_timeout: Keyword.get(config, :connect_timeout, 5_000)
    ]
  end
end
