defmodule AshScylla.FilterFidelityTest do
  @moduledoc """
  Verifies that the data layer is honest about the filter operators it can
  translate into CQL.

  Two things are checked:

    * `can?/2` reports exactly the operators the query builder can translate,
      so Ash never builds a filter the data layer cannot express.
    * The translator rejects an operator it has no CQL equivalent for, instead
      of silently turning it into an equality test — which used to return the
      wrong rows without any error.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.QueryBuilder

  describe "can?/2 for filter expressions" do
    test "is true for the operators the query builder can translate" do
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.Eq{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.NotEq{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.GreaterThan{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.GreaterThanOrEqual{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.LessThan{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.LessThanOrEqual{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.In{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.IsNil{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.Has{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Operator.Overlaps{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Function.Contains{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Function.StringStartsWith{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Function.StringEndsWith{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Function.Fragment{}})
    end

    test "is false for an operator it cannot translate" do
      # An operator the query builder has no CQL equivalent for.
      refute DataLayer.can?(
               nil,
               {:filter_expr, %Ash.Query.Operator.Eq{operator: :is_distinct_from}}
             )

      # Nor for something that is not an operator or a function at all.
      refute DataLayer.can?(nil, {:filter_expr, %{}})
    end

    test "is true for a function, which the data layer evaluates in Elixir" do
      # A function is supported even when the data layer cannot express it in
      # a WHERE clause: the data layer evaluates function expressions in
      # Elixir when it computes a calculation, and Ash consults this same
      # capability while hydrating a calculation's expression.
      #
      # A function that reaches a WHERE clause is still rejected — by the
      # translator, not by this capability.
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Function.IsDistinctFrom{}})
      assert DataLayer.can?(nil, {:filter_expr, %Ash.Query.Function.CountNils{}})
    end
  end

  describe "translating an operator" do
    test "rejects an operator with no CQL equivalent" do
      filter = %{
        operator: :is_distinct_from,
        left: %{name: :name},
        right: %{value: "other"}
      }

      assert_raise AshScylla.Error, ~r/cannot be expressed in CQL/, fn ->
        QueryBuilder.filter_to_cql(filter)
      end
    end

    test "does not turn an unknown operator into an equality test" do
      filter = %{
        operator: :totally_unknown_operator,
        left: %{name: :name},
        right: %{value: "other"}
      }

      error =
        assert_raise AshScylla.Error, fn ->
          QueryBuilder.filter_to_cql(filter)
        end

      # The error names the operator, and the statement was never built.
      assert error.message =~ "totally_unknown_operator"
    end

    test "still translates the operators it supports" do
      {cql, params} =
        QueryBuilder.filter_to_cql(%{
          operator: :eq,
          left: %{name: :name},
          right: %{value: "Ada"}
        })

      assert cql == "name = ?"
      assert params == ["Ada"]
    end
  end
end
