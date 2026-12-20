defmodule AshScylla.DataLayer.FilterValidatorBranchesTest do
  @moduledoc """
  Covers the write-filter and calculation-expression validation branches of
  `AshScylla.DataLayer.FilterValidator`.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer.FilterValidator

  @resource AshScylla.TestResource

  describe "validate_write_filter/2" do
    test "a filter on primary key columns is accepted" do
      filters = [%{operator: :eq, left: %{name: :id}, right: %{value: "x"}}]

      assert FilterValidator.validate_write_filter(@resource, filters) == :ok
    end

    test "a filter on a non-key column is refused, naming the column and the keys" do
      filters = [%{operator: :eq, left: %{name: :name}, right: %{value: "x"}}]

      error =
        assert_raise AshScylla.Error, fn ->
          FilterValidator.validate_write_filter(@resource, filters)
        end

      assert error.message =~ "name"
      assert error.message =~ "primary key columns"
      assert error.message =~ "UPDATE or a DELETE"
    end
  end

  describe "validate_calculation_filters/2" do
    test "a reference to an attribute is validated" do
      calculations = [%{name: :shout, expression: %Ash.Query.Ref{attribute: :name}}]

      assert FilterValidator.validate_calculation_filters(@resource, calculations) == :ok
    end

    test "a function call has its arguments walked" do
      calculations = [
        %{name: :upper, expression: %{arguments: [%Ash.Query.Ref{attribute: :name}]}}
      ]

      assert FilterValidator.validate_calculation_filters(@resource, calculations) == :ok
    end

    test "an expression-module calculation reads its expr option" do
      calculations = [
        %{
          name: :expr_calc,
          module: Ash.Resource.Calculation.Expression,
          opts: [expr: %Ash.Query.Ref{attribute: :name}]
        }
      ]

      assert FilterValidator.validate_calculation_filters(@resource, calculations) == :ok
    end

    test "a calculation with no expression is ignored" do
      assert FilterValidator.validate_calculation_filters(@resource, [%{name: :plain}]) == :ok
    end

    test "a reference to an unknown attribute is refused" do
      calculations = [%{name: :bad, expression: %Ash.Query.Ref{attribute: :not_a_column}}]

      error =
        assert_raise AshScylla.Error, fn ->
          FilterValidator.validate_calculation_filters(@resource, calculations)
        end

      assert error.message =~ "not_a_column"
    end
  end
end
