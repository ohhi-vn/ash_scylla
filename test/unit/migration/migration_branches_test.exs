defmodule AshScylla.MigrationBranchesTest do
  @moduledoc """
  Branch-level coverage for `AshScylla.Migration` secondary-index option
  rendering: the non-struct fallbacks, the custom index class, and every
  option-value shape.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer.SecondaryIndex
  alias AshScylla.Migration

  describe "secondary_index_statements/3 option rendering" do
    test "renders every option value shape" do
      index = %SecondaryIndex{
        columns: [:email],
        name: nil,
        options: [flag: true, count: 42, mode: :fast, day: ~D[2024-01-01]]
      }

      assert [statement] = Migration.secondary_index_statements("users", [index], [])

      assert statement =~ ~s|CREATE INDEX IF NOT EXISTS idx_users_email ON "users" ("email")|
      refute statement =~ "CREATE CUSTOM INDEX"

      assert statement =~
               "WITH OPTIONS = {'flag': true, 'count': 42, 'mode': 'fast', 'day': '2024-01-01'}"
    end

    test "generates a CUSTOM INDEX using the custom option as index class" do
      index = %SecondaryIndex{
        columns: [:email],
        name: "idx_custom",
        options: [custom: "com.example.Index", analyzer: "standard"]
      }

      assert [statement] = Migration.secondary_index_statements("users", [index], [])

      assert statement =~ "CREATE CUSTOM INDEX IF NOT EXISTS idx_custom_email"
      assert statement =~ "USING 'com.example.Index'"
      assert statement =~ "WITH OPTIONS = {'analyzer': 'standard'}"
    end

    test "index without an options list renders a plain index" do
      index = %{columns: [:email], name: nil}

      assert Migration.secondary_index_statements("users", [index], []) == [
               ~s|CREATE INDEX IF NOT EXISTS idx_users_email ON "users" ("email")|
             ]
    end
  end
end
