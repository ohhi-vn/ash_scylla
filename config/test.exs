import Config

config :logger, level: :warning

# Required by Ash >= 3.33 for string length constraints.
config :ash, default_string_length_count: :codepoints

# Test configuration for AshScylla
config :ash_scylla, ash_domains: [AshScylla.TestDomain, AshScylla.SecondTestDomain]

config :ash_scylla, AshScylla.TestRepo,
  nodes: ["127.0.0.1:9042"],
  keyspace: "ash_scylla_test",
  connect_timeout: 5_000

config :ash_scylla, AshScylla.SecondTestRepo,
  nodes: ["127.0.0.1:9042"],
  keyspace: "ash_scylla_second_repo_test",
  connect_timeout: 5_000

# For integration tests with testcontainer_ex (see test/scylla_integration_test.exs):
# The configuration is done dynamically in the test setup with:
#
#   repo_config = [
#     nodes: ["#{host}:#{port}"],
#     connect_timeout: 60_000
#   ]
#
#   {:ok, _} = TestRepo.start_link(repo_config)
