defmodule AshScylla.ConnectionOptionsTest do
  @moduledoc """
  Unit tests for the pure helper functions of `AshScylla.Connection`.

  These cover the option-forwarding and parameter-encoding helpers that do
  not require a running database, so they run in the default test suite.

  The database-backed connection lifecycle tests live in
  `test/integration/connection_test.exs`.
  """
  use ExUnit.Case, async: true

  alias AshScylla.Connection

  # ── build_xandra_opts/2 (keyspace + pool forwarding) ───────────────────────

  describe "build_xandra_opts/2 (keyspace + pool forwarding)" do
    test "forwards :keyspace to Xandra so it is applied to every pooled connection" do
      opts = [
        nodes: ["127.0.0.1:9042"],
        keyspace: "my_keyspace",
        connect_timeout: 1234,
        authentication: {:plain, "u", "p"}
      ]

      xandra_opts = Connection.build_xandra_opts(opts, ["127.0.0.1:9042"])

      # The keyspace must reach Xandra so that a Xandra.Cluster pool applies
      # `USE keyspace` to *all* connections in the pool (not just one), which is
      # what prevents the "No keyspace has been specified" error on reads.
      assert Keyword.get(xandra_opts, :keyspace) == "my_keyspace"
      assert Keyword.get(xandra_opts, :nodes) == ["127.0.0.1:9042"]
      assert Keyword.get(xandra_opts, :connect_timeout) == 1234
      assert Keyword.get(xandra_opts, :authentication) == {:plain, "u", "p"}
    end

    test "forwards :pool_size so the connection pool can be sized" do
      opts = [nodes: ["127.0.0.1:9042"], keyspace: "ks", pool_size: 8]
      xandra_opts = Connection.build_xandra_opts(opts, ["127.0.0.1:9042"])
      assert Keyword.get(xandra_opts, :pool_size) == 8
    end

    test "omits :keyspace when not configured" do
      opts = [nodes: ["127.0.0.1:9042"]]
      xandra_opts = Connection.build_xandra_opts(opts, ["127.0.0.1:9042"])
      refute Keyword.has_key?(xandra_opts, :keyspace)
    end

    test "omits :pool_size when not configured" do
      opts = [nodes: ["127.0.0.1:9042"], keyspace: "ks"]
      xandra_opts = Connection.build_xandra_opts(opts, ["127.0.0.1:9042"])
      refute Keyword.has_key?(xandra_opts, :pool_size)
    end

    test "does not leak unknown options into Xandra opts" do
      opts = [nodes: ["127.0.0.1:9042"], keyspace: "ks", name: MyTestConn, foo: :bar]
      xandra_opts = Connection.build_xandra_opts(opts, ["127.0.0.1:9042"])
      refute Keyword.has_key?(xandra_opts, :name)
      refute Keyword.has_key?(xandra_opts, :foo)
    end
  end

  # ── typed_params/1 ────────────────────────────────────────────────────────

  describe "typed_params/1" do
    test "integers are tagged as bigint" do
      params = Connection.typed_params([10, 250, 1000])
      assert params == [{"bigint", 10}, {"bigint", 250}, {"bigint", 1000}]
    end

    test "large integers are tagged as bigint" do
      params = Connection.typed_params([2_147_483_648, -2_147_483_649, 9_999_999_999])

      assert params == [
               {"bigint", 2_147_483_648},
               {"bigint", -2_147_483_649},
               {"bigint", 9_999_999_999}
             ]
    end

    test "limit value 250 is passed as raw integer (query_builder.ex tags it as int)" do
      # Connection.type_value tags all integers as bigint
      # The LIMIT int32 fix is in query_builder.ex which tags the limit as {"int", limit}
      params = Connection.typed_params(["active", 250])
      assert params == [{"text", "active"}, {"bigint", 250}]
    end

    test "passes through already-typed tuples" do
      params = Connection.typed_params([{"int", 10}, {"text", "hello"}])
      assert params == [{"int", 10}, {"text", "hello"}]
    end

    test "floats are tagged as double" do
      params = Connection.typed_params([3.14])
      assert params == [{"double", 3.14}]
    end

    test "booleans are tagged as boolean" do
      params = Connection.typed_params([true, false])
      assert params == [{"boolean", true}, {"boolean", false}]
    end

    test "nil is encoded as bare nil" do
      params = Connection.typed_params([nil])
      assert params == [nil]
    end

    test "nil alongside other params is encoded correctly" do
      params = Connection.typed_params(["hello", nil, 42, nil])
      assert params == [{"text", "hello"}, nil, {"bigint", 42}, nil]
    end

    test "atoms are encoded as text via to_string" do
      params = Connection.typed_params([:active])
      assert params == [{"text", "active"}]
    end
  end
end
