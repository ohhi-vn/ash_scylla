defmodule AshScylla.FilterCharacterizationTest do
  @moduledoc """
  Characterization tests for the filter shapes QueryBuilder accepts.

  These tests pin the current CQL and parameters for each supported input
  shape before internal filter dispatch is consolidated. Refactors must keep
  these public `filter_to_cql/1` results unchanged.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer.QueryBuilder

  describe "comparison filters" do
    test "legacy map with a value expression" do
      filter = %{operator: :eq, left: %{name: :name}, right: %{value: "Ada"}}

      assert QueryBuilder.filter_to_cql(filter) == {"name = ?", ["Ada"]}
    end

    test "legacy map with a raw right-hand value" do
      filter = %{operator: :eq, left: %{name: :name}, right: "Ada"}

      assert QueryBuilder.filter_to_cql(filter) == {"name = ?", ["Ada"]}
    end

    test "Ash reference on the left with a raw right-hand value" do
      filter = %{
        operator: :eq,
        left: %Ash.Query.Ref{attribute: :name},
        right: "Ada"
      }

      assert QueryBuilder.filter_to_cql(filter) == {"name = ?", ["Ada"]}
    end

    test "Ash operator structs" do
      assert QueryBuilder.filter_to_cql(%Ash.Query.Operator.Eq{
               left: %{name: :name},
               right: %{value: "Ada"}
             }) == {"name = ?", ["Ada"]}

      assert QueryBuilder.filter_to_cql(%Ash.Query.Operator.GreaterThan{
               left: %{name: :age},
               right: %{value: 18}
             }) == {"age > ?", [18]}
    end

    test "Ash call used as an operator" do
      filter = %Ash.Query.Call{
        name: :eq,
        args: [%{name: :name}, %{value: "Ada"}],
        operator?: true
      }

      assert QueryBuilder.filter_to_cql(filter) == {"name = ?", ["Ada"]}
    end

    test "legacy op/name map" do
      filter = %{op: :eq, name: :name, right: %{value: "Ada"}}

      assert QueryBuilder.filter_to_cql(filter) == {"name = ?", ["Ada"]}
    end
  end

  describe "IN filters" do
    test "legacy map with a list value" do
      filter = %{
        operator: :in,
        left: %{name: :status},
        right: %{value: ["active", "pending"]}
      }

      assert QueryBuilder.filter_to_cql(filter) ==
               {"status IN (?, ?)", ["active", "pending"]}
    end

    test "Ash In operator struct" do
      filter = %Ash.Query.Operator.In{
        left: %{name: :status},
        right: ["active", "pending"]
      }

      assert QueryBuilder.filter_to_cql(filter) ==
               {"status IN (?, ?)", ["active", "pending"]}
    end
  end

  describe "LIKE and string function filters" do
    test "starts_with with a value expression embeds the wildcard in the parameter" do
      filter = %{
        operator: :starts_with,
        left: %{name: :name},
        right: %{value: "Ad"}
      }

      assert QueryBuilder.filter_to_cql(filter) == {"name LIKE ?", ["%Ad"]}
    end

    test "starts_with with a raw value" do
      filter = %{operator: :starts_with, left: %{name: :name}, right: "Ad"}

      assert QueryBuilder.filter_to_cql(filter) == {"name LIKE ?", ["%Ad"]}
    end

    test "Ash Contains function struct" do
      filter = %Ash.Query.Function.Contains{
        arguments: [%{name: :name}, "da"]
      }

      assert QueryBuilder.filter_to_cql(filter) == {"name LIKE ?", ["%da%"]}
    end

    test "legacy function map in Ash function shape" do
      filter = %{
        __function__?: true,
        name: :contains,
        arguments: [%{name: :name}, "da"]
      }

      assert QueryBuilder.filter_to_cql(filter) == {"name LIKE ?", ["%da%"]}
    end

    test "legacy function map in args shape" do
      filter = %{name: :contains, args: [%{name: :name}, "da"]}

      assert QueryBuilder.filter_to_cql(filter) == {"name LIKE ?", ["%da%"]}
    end

    test "Ash StringStartsWith function struct" do
      filter = %Ash.Query.Function.StringStartsWith{
        arguments: [%{name: :name}, "Ad"]
      }

      assert QueryBuilder.filter_to_cql(filter) == {"name LIKE ?", ["%Ad"]}
    end

    test "legacy string_starts_with function map" do
      filter = %{
        __function__?: true,
        name: :string_starts_with,
        arguments: [%{name: :name}, "Ad"]
      }

      assert QueryBuilder.filter_to_cql(filter) == {"name LIKE ?", ["%Ad"]}
    end
  end

  describe "null, collection, token, and overlap filters" do
    test "is_nil true and false" do
      assert QueryBuilder.filter_to_cql(%{
               operator: :is_nil,
               left: %{name: :name},
               right: %{value: true}
             }) == {"name IS NULL", []}

      assert QueryBuilder.filter_to_cql(%{
               operator: :is_nil,
               left: %{name: :name},
               right: %{value: false}
             }) == {"name IS NOT NULL", []}
    end

    test "has maps to CONTAINS" do
      filter = %{operator: :has, left: %{name: :tags}, right: %{value: "x"}}

      assert QueryBuilder.filter_to_cql(filter) == {"tags CONTAINS ?", ["x"]}
    end

    test "contains_key maps to CONTAINS KEY" do
      filter = %{
        operator: :contains_key,
        left: %{name: :attrs},
        right: %{value: "key"}
      }

      assert QueryBuilder.filter_to_cql(filter) == {"attrs CONTAINS KEY ?", ["key"]}
    end

    test "token builds a TOKEN comparison" do
      filter = %{
        operator: :token,
        left: %{name: :id},
        right: %{value: ["a", "b"]}
      }

      assert QueryBuilder.filter_to_cql(filter) ==
               {"TOKEN(id) = TOKEN(?, ?)", ["a", "b"]}
    end

    test "single-value overlaps maps to CONTAINS" do
      filter = %Ash.Query.Operator.Overlaps{
        left: %{name: :tags},
        right: ["x"]
      }

      assert QueryBuilder.filter_to_cql(filter) == {"tags CONTAINS ?", ["x"]}
    end

    test "multi-value overlaps is rejected" do
      filter = %Ash.Query.Operator.Overlaps{
        left: %{name: :tags},
        right: ["x", "y"]
      }

      assert_raise AshScylla.Error, ~r/CQL does not support OR/, fn ->
        QueryBuilder.filter_to_cql(filter)
      end
    end
  end

  describe "boolean and wrapped filters" do
    test "Ash BooleanExpression with AND" do
      filter = %Ash.Query.BooleanExpression{
        op: :and,
        left: %{operator: :eq, left: %{name: :a}, right: %{value: 1}},
        right: %{operator: :gt, left: %{name: :b}, right: %{value: 2}}
      }

      assert QueryBuilder.filter_to_cql(filter) == {"a = ? AND b > ?", [1, 2]}
    end

    test "legacy AND map" do
      filter = %{
        op: :and,
        left: %{operator: :eq, left: %{name: :a}, right: %{value: 1}},
        right: %{operator: :gt, left: %{name: :b}, right: %{value: 2}}
      }

      assert QueryBuilder.filter_to_cql(filter) == {"a = ? AND b > ?", [1, 2]}
    end

    test "same-field OR equality rewrites to IN" do
      filter = %{
        op: :or,
        left: %{operator: :eq, left: %{name: :status}, right: %{value: "a"}},
        right: %{operator: :eq, left: %{name: :status}, right: %{value: "b"}}
      }

      assert QueryBuilder.filter_to_cql(filter) == {"status IN (?, ?)", ["a", "b"]}
    end

    test "Ash.Filter wrapper delegates to its expression" do
      filter = %Ash.Filter{
        expression: %{
          operator: :eq,
          left: %{name: :name},
          right: %{value: "Ada"}
        }
      }

      assert QueryBuilder.filter_to_cql(filter) == {"name = ?", ["Ada"]}
    end
  end

  describe "fragment and unsupported filters" do
    test "Ash Fragment function preserves raw CQL and binds expressions" do
      {:ok, fragment} = Ash.Query.Function.Fragment.new(["age > ?", 18])

      assert QueryBuilder.filter_to_cql(fragment) == {"(age > ?)", [18]}
    end

    test "unsupported operator raises and names the operator" do
      filter = %{
        operator: :totally_unknown_operator,
        left: %{name: :name},
        right: %{value: "Ada"}
      }

      error =
        assert_raise AshScylla.Error, fn ->
          QueryBuilder.filter_to_cql(filter)
        end

      assert error.message =~ ":totally_unknown_operator"
      assert error.message =~ "cannot be expressed in CQL"
    end
  end
end
