defmodule AshScylla.Error.ScyllaErrorBranchesTest do
  @moduledoc """
  Covers the error-classification branches of
  `AshScylla.Error.ScyllaError` that the edge-case tests do not reach.
  """

  use ExUnit.Case, async: true

  alias AshScylla.Error.ScyllaError

  test "from_error/1 classifies a timeout" do
    error = ScyllaError.from_error(:timeout)

    assert error.type == :timeout
    assert error.reason == :timeout
    assert error.original_error == :timeout
    assert error.suggestion =~ "timeout"
  end

  test "a schema error keeps the server message and flags a missing table" do
    error =
      ScyllaError.from_xandra_error(%Xandra.Error{
        reason: "InvalidRequestException: unconfigured table users",
        message: "unconfigured table users"
      })

    assert error.type == :schema_error
    assert error.message == "Schema error: unconfigured table users"
    assert error.suggestion =~ "table doesn't exist"
  end

  test "a schema error without a missing table keeps the generic suggestion" do
    error =
      ScyllaError.from_xandra_error(%Xandra.Error{
        reason: :invalid,
        message: "something else"
      })

    assert error.type == :schema_error
    assert error.message == "Schema error: something else"
    assert error.suggestion =~ "Check that all referenced tables"
  end

  test "a schema error with no message formats the reason" do
    error =
      ScyllaError.from_xandra_error(%Xandra.Error{
        reason: :invalid,
        message: ""
      })

    assert error.type == :schema_error
    assert error.message =~ "invalid"
  end

  test "a query error naming the primary key suggests checking it" do
    error =
      ScyllaError.from_xandra_error(%Xandra.Error{
        reason: "InvalidRequestException: Missing PRIMARY KEY columns",
        message: ""
      })

    assert error.type == :query_error
    assert error.suggestion =~ "primary key"
  end
end
