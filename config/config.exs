import Config

# Required by Ash >= 3.33 for string length constraints.
config :ash, default_string_length_count: :codepoints

# This file contains configuration examples for AshScylla with connection pool tuning.
# Copy the appropriate configuration to your app's config/config.exs

# AshScylla.DataLayer doubles as the Ash extension, so `mix ash.codegen` and
# `mix ash.migrate` discover it automatically. If your Ash version does not
# auto-discover the data layer as an extension, register it explicitly here:
#
#     config :ash, extensions: [AshScylla.Extension]

# (No explicit registration is required for current Ash versions — the data
# layer module is discovered via the Spark.Dsl.Extension behaviour.)

# ============================================
# Basic Development Configuration
# ============================================
#
# The node the test suite connects to can be overridden, which is useful when
# another project on the machine already runs a ScyllaDB on the default port —
# two suites sharing one server interfere with each other.
#
#   SCYLLA_HOST / SCYLLA_PORT     a single node (the same variables the
#                                 database-backed test files use)
#   ASH_SCYLLA_TEST_NODES         a comma-separated list of "host:port"
#
test_nodes =
  cond do
    host = System.get_env("SCYLLA_HOST") ->
      port = System.get_env("SCYLLA_PORT") || "9042"
      ["#{host}:#{port}"]

    nodes = System.get_env("ASH_SCYLLA_TEST_NODES") ->
      nodes |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    true ->
      ["127.0.0.1:9042"]
  end

config :ash_scylla, AshScylla.TestRepo,
  nodes: test_nodes,
  keyspace: "ash_scylla_dev",
  connect_timeout: 5_000

# ============================================
# Production Configuration Example
# ============================================
# config :my_app, MyApp.Repo,
#   nodes: ["scylla-1:9042", "scylla-2:9042", "scylla-3:9042"],
#   keyspace: "my_app_prod",
#   connect_timeout: 10_000

# ============================================
# Connection Tuning Guidelines
# ============================================
#
# connect_timeout:
#   - TCP connection timeout
#   - Usually 5_000 - 10_000 milliseconds
