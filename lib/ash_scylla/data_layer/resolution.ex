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

defmodule AshScylla.DataLayer.Resolution do
  @moduledoc """
  How a resource is bound to a table, a keyspace and a repository.

  The resolution rules are the ones an application with several domains,
  several repositories and several tenants relies on:

    * the **table** a resource reads from and writes to;
    * the **keyspace** its statements are issued against;
    * the **repository** those statements are issued through.

  Each of them is resolved from the resource's own declaration first, and
  from the repository (or the domain) afterwards.
  """

  alias Ash.Resource.Info
  alias AshScylla.DataLayer.Dsl
  alias AshScylla.DataLayer.QueryBuilder

  @doc """
  The table a resource's statements are issued against.

  The rule:

    * a table the resource declares (`scylla { table ... }`) always wins;
    * otherwise the name is derived from the resource's name and the name of
      the domain it belongs to — the last two segments of the
      domain-qualified name, underscored and joined with an underscore:

          MyApp.Games.Stats  ->  games_stats
          MyApp.Stats        ->  my_app_stats

    * a resource that belongs to no domain is named after its own last
      segment.

  Two resources with the same name in different domains therefore resolve to
  different tables.
  """
  @spec table_name(module(), module() | nil) :: String.t()
  def table_name(resource, domain \\ nil) do
    resource
    |> raw_table_name(domain)
    |> QueryBuilder.cql_identifier()
  end

  @doc """
  The unquoted, validated table name of a resource.

  Unlike `table_name/2` this does not run the name through
  `AshScylla.DataLayer.QueryBuilder.cql_identifier/1`, so it never returns a
  double-quoted CQL display form.
  """
  @spec raw_table_name(module(), module() | nil) :: String.t()
  def raw_table_name(resource, domain \\ nil) do
    case Dsl.table(resource) do
      nil -> derived_table_name(resource, domain)
      table -> to_string(table) |> AshScylla.Identifier.sanitize!()
    end
  end

  # The derived name, with the `@table` module attribute — which some
  # resources set instead of declaring a table in their `scylla` block — as
  # the last resort.
  defp derived_table_name(resource, domain) do
    table_attr =
      try do
        Module.get_attribute(resource, :table)
      rescue
        ArgumentError -> nil
      end

    case table_attr do
      nil -> derive_table_name(resource, domain)
      "" -> derive_table_name(resource, domain)
      table -> to_string(table)
    end
  end

  @doc """
  The name a resource's table is derived from, when it declares none.
  """
  @spec derive_table_name(module(), module() | nil) :: String.t()
  def derive_table_name(resource, domain) do
    resource_segment = resource |> Module.split() |> List.last()

    domain_segments =
      case domain do
        nil -> []
        domain -> Module.split(domain)
      end

    segments = domain_segments ++ [resource_segment]

    segments
    |> Enum.take(-2)
    |> Enum.map_join("_", &Macro.underscore/1)
  end

  @doc """
  The repository a resource's statements are issued through.

  The order is:

    1. the repository the resource declares (`scylla { repo ... }`);
    2. the repository configured for the resource's domain;
    3. the resource's `@repo` module attribute;
    4. an explicit error naming the resource.

  The domain's repository is consulted before the module attribute, because a
  domain-level repository is the more specific intent in an application that
  hosts several domains.

  A domain's repository is configured in the application environment:

      config :ash_scylla, MyApp.Games, repo: MyApp.GamesRepo
  """
  @spec repo(module()) :: module()
  def repo(resource) do
    case cached_repo(resource) do
      nil ->
        repo = resolve_repo(resource)
        cache_repo(resource, repo)
        repo

      repo ->
        repo
    end
  end

  @doc """
  The repository configured for a domain, if any.
  """
  @spec domain_repo(module()) :: module() | nil
  def domain_repo(domain) when is_atom(domain) do
    case Application.get_env(:ash_scylla, domain) do
      nil ->
        nil

      config when is_list(config) ->
        Keyword.get(config, :repo)

      config when is_map(config) ->
        Map.get(config, :repo)

      _other ->
        nil
    end
  end

  def domain_repo(_domain), do: nil

  @doc """
  The keyspace a resource's statements are issued against.

  The resource's own declaration wins; otherwise the keyspace configured on
  the repository that serves the resource is used.
  """
  @spec keyspace(module()) :: String.t() | nil
  def keyspace(resource) do
    case Dsl.keyspace(resource) do
      nil -> repo_keyspace(resource)
      keyspace -> keyspace
    end
  end

  @doc """
  The keyspace configured on the repository that serves a resource.
  """
  @spec repo_keyspace(module()) :: String.t() | nil
  def repo_keyspace(resource) do
    repo = repo(resource)

    # `function_exported?/3` is false for a module that has not been loaded
    # yet, so load the repo first — otherwise a configured keyspace is missed
    # depending on whether anything happened to load the repo earlier.
    if Code.ensure_loaded?(repo) and function_exported?(repo, :keyspace, 0) do
      repo.keyspace()
    end
  rescue
    # No repo configured for this resource (e.g. non-AshScylla test doubles).
    _ -> nil
  end

  # ── Repository resolution ──────────────────────────────────────────────────

  defp resolve_repo(resource) do
    case Dsl.repo(resource) do
      nil ->
        case domain_repo(domain_of(resource)) do
          nil -> attribute_repo(resource)
          repo -> repo
        end

      repo ->
        repo
    end
  end

  # The domain a resource belongs to.
  #
  # A resource that is not a Spark DSL module — a resource defined in a test
  # file, for instance — has no domain to report.
  @spec domain_of(module()) :: module() | nil
  defp domain_of(resource) do
    Info.domain(resource)
  rescue
    _ -> nil
  end

  defp attribute_repo(resource) do
    case Dsl.repo_attribute(resource) do
      nil -> raise_no_repo(resource)
      repo -> repo
    end
  end

  @spec raise_no_repo(module()) :: no_return()
  defp raise_no_repo(resource) do
    raise """
    No repo configured for #{inspect(resource)}.

    To fix this, add a repo to your resource's scylla DSL block:

        import AshScylla.DataLayer.Dsl

        scylla do
          repo MyApp.Repo
          table "my_table"
        end

    Or configure a repo for the domain the resource belongs to:

        config :ash_scylla, MyApp.MyDomain, repo: MyApp.Repo

    Or set it as a module attribute:

        @repo MyApp.Repo

    The repo must use AshScylla.Repo.
    """
  end

  # The repository of a resource is fixed for the lifetime of the process (it
  # is derived from static DSL config, the domain's configuration and a module
  # attribute), so this ETS cache is intentionally permanent — there is no
  # invalidation path by design. An unexplained persistent ETS table here is
  # expected, not a leak.
  defp cached_repo(resource) do
    case :ets.whereis(:ash_scylla_repo_cache) do
      :undefined ->
        nil

      _table ->
        case :ets.lookup(:ash_scylla_repo_cache, resource) do
          [{^resource, repo}] -> repo
          [] -> nil
        end
    end
  rescue
    _ -> nil
  end

  defp cache_repo(resource, repo) do
    case :ets.whereis(:ash_scylla_repo_cache) do
      :undefined -> :ok
      _table -> :ets.insert(:ash_scylla_repo_cache, {resource, repo})
    end
  rescue
    _ -> :ok
  end
end
