# Test environment setup.
# Container engine host (CONTAINER_ENGINE_HOST / DOCKER_HOST) is auto-detected by testcontainer_ex.
# The TESTCONTAINERS_PULL_POLICY is set via .testcontainer_ex.properties.

# The node the second test repository connects to. It defaults to the second
# node of `ASH_SCYLLA_TEST_NODES`, so that a developer pointing the suite at
# their own ScyllaDB has one variable to set.
second_repo_node = fn ->
  case System.get_env("ASH_SCYLLA_TEST_NODES") do
    nil ->
      "127.0.0.1:9052"

    nodes ->
      case nodes |> String.split(",", trim: true) |> Enum.map(&String.trim/1) do
        [_first, second | _] -> second
        [first] -> first
        [] -> "127.0.0.1:9052"
      end
  end
end

# config/test.exs is not auto-loaded by Mix (config/config.exs does not import
# per-environment configs), so register the multi-domain test configuration
# here so domain discovery and repo-level keyspace resolution are deterministic.
Application.put_env(:ash_scylla, :ash_domains, [
  AshScylla.TestDomain,
  AshScylla.SecondTestDomain
])

Application.put_env(:ash_scylla, AshScylla.SecondTestRepo,
  nodes: [second_repo_node.()],
  keyspace: "ash_scylla_second_repo_test",
  connect_timeout: 5_000
)

# A repository whose reads use a page size of five rows, so that a read whose
# result spans several server pages can be observed.
Application.put_env(:ash_scylla, AshScylla.PagedReadRepo,
  nodes: ["127.0.0.1:9042"],
  keyspace: "ash_scylla_paged_read_test",
  page_size: 5,
  connect_timeout: 5_000
)

# A repository whose statements time out immediately, so that a statement
# which exceeds the configured timeout can be observed.
Application.put_env(:ash_scylla, AshScylla.TimeoutRepo,
  nodes: ["127.0.0.1:9042"],
  keyspace: "ash_scylla_timeout_test",
  timeout: 1,
  page_size: 20_000,
  connect_timeout: 5_000
)

# A domain whose resources declare no repository of their own: the repository
# they are bound to is the one configured for the domain.
Application.put_env(:ash_scylla, AshScylla.ThirdTestDomain, repo: AshScylla.SecondTestRepo)

# Ensure the repo cache ETS table exists (created by Application in production)
# Tests that don't start the app need this to exist.
case :ets.info(:ash_scylla_repo_cache) do
  :undefined ->
    :ets.new(:ash_scylla_repo_cache, [:set, :public, :named_table, read_concurrency: true])

  _ ->
    :ok
end

# Load test support files
Code.require_file("test/support/test_repo.ex")
Code.require_file("test/support/second_test_repo.ex")

# ScyllaContainer module is always loaded (pure module, no side effects at load time)
Code.require_file("test/support/scylla_container.ex")

Code.require_file("test/support/container_engine.ex")
Code.require_file("test/support/schema_fixtures.ex")

# Probe whether a database is reachable *before* any test module is loaded.
#
# The database-backed test files carry a dynamic `:skip` tag whose value is
# evaluated when the module is loaded, which happens after this file has run.
# Probing here means the cost is paid once and the result is available to
# every test module.
AshScylla.Test.Database.warmup!()

# Load test resource definitions (must be before ExUnit.start so protocols are consolidated)
Code.require_file("test/support/test_resource.ex")
Code.require_file("test/support/test_resource_with_indexes.ex")
Code.require_file("test/support/test_resource_composite_pk.ex")
Code.require_file("test/support/paged_read_resource.ex")
Code.require_file("test/support/timeout_resource.ex")
Code.require_file("test/support/aggregate_resource.ex")
Code.require_file("test/support/tenant_resource.ex")
Code.require_file("test/support/ttl_resource.ex")
Code.require_file("test/support/test_domain.ex")
Code.require_file("test/support/second_test_domain_resource.ex")
Code.require_file("test/support/second_test_domain_repo_backed_resource.ex")
Code.require_file("test/support/second_test_domain.ex")
Code.require_file("test/support/third_test_domain.ex")

ExUnit.start(max_cases: 4)
