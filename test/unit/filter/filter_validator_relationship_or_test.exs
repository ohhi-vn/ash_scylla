defmodule AshScylla.FilterValidatorRelationshipOrTest do
  @moduledoc """
  Covers the handling of disjunctions (which CQL cannot express), function-call
  column extraction, base_filter validation, and EXISTS filter validation.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer.FilterValidator
  alias AshScylla.DataLayer.QueryBuilder

  defmodule FvxNoRelationshipsResource do
    def __ash_scylla__(:secondary_indexes), do: []
    def __ash_scylla__(_), do: nil
  end

  defmodule FvxBaseFilterListResource do
    def __ash_scylla__(:secondary_indexes), do: []

    def __ash_scylla__(:base_filter),
      do: [%{operator: :eq, left: %{name: :id}, right: %{value: "x"}}]

    def __ash_scylla__(_), do: nil
  end

  defmodule FvxBaseFilterEmptyResource do
    def __ash_scylla__(:secondary_indexes), do: []
    def __ash_scylla__(:base_filter), do: []
    def __ash_scylla__(_), do: nil
  end

  describe "validate_base_filter/1" do
    test "validates each filter in a list base_filter" do
      assert FilterValidator.validate_base_filter(FvxBaseFilterListResource) == :ok
    end

    test "raises when a list base_filter references an unknown column" do
      filters = [%{operator: :eq, left: %{name: :nope}, right: %{value: 1}}]

      assert_raise AshScylla.Error, ~r/requires a secondary index/, fn ->
        FilterValidator.validate_filters(FvxBaseFilterListResource, filters)
      end
    end

    test "returns ok for an empty list base_filter" do
      assert FilterValidator.validate_base_filter(FvxBaseFilterEmptyResource) == :ok
    end
  end

  describe "disjunctions" do
    # CQL has no OR. The query builder owns disjunction handling: a
    # disjunction over a single field is rewritten to IN, and one that
    # cannot be expressed raises an error carrying the two operands so the
    # data layer can split the query and merge the results.

    test "a same-field OR is rewritten to IN" do
      filter = %{
        op: :or,
        left: %{operator: :eq, left: %{name: :status}, right: %{value: "a"}},
        right: %{operator: :eq, left: %{name: :status}, right: %{value: "b"}}
      }

      assert {cql, params} = QueryBuilder.filter_to_cql(filter)
      assert cql =~ "IN"
      assert length(params) == 2
    end

    test "a same-field OR with op keys on both sides is rewritten to IN" do
      filter = %{
        op: :or,
        left: %{op: :eq, left: %{name: :status}, right: %{value: "a"}},
        right: %{op: :eq, left: %{name: :status}, right: %{value: "b"}}
      }

      assert {cql, _params} = QueryBuilder.filter_to_cql(filter)
      assert cql =~ "IN"
    end

    test "an OR across different fields raises a splittable error" do
      filter = %{
        op: :or,
        left: %{operator: :eq, left: %{name: :status}, right: %{value: "a"}},
        right: %{operator: :eq, left: %{name: :email}, right: %{value: "b"}}
      }

      error =
        assert_raise AshScylla.Error, ~r/CQL does not support OR across different fields/, fn ->
          QueryBuilder.filter_to_cql(filter)
        end

      # The operands travel with the error so the data layer can split the
      # query into two and merge the results.
      assert {_left, _right} = error.or_split
    end

    test "an expression-wrapped OR raises a splittable error" do
      filter = %{
        op: :or,
        left: %{expression: %{operator: :eq, left: %{name: :status}, right: %{value: "a"}}},
        right: %{expression: %{operator: :eq, left: %{name: :status}, right: %{value: "b"}}}
      }

      error =
        assert_raise AshScylla.Error, ~r/CQL does not support OR/, fn ->
          QueryBuilder.filter_to_cql(filter)
        end

      assert {_left, _right} = error.or_split
    end

    test "a wrapped OR across different fields raises a splittable error" do
      filter = %{expression: %{op: :or, left: %{name: :a}, right: %{name: :b}}}

      assert_raise AshScylla.Error, ~r/CQL does not support OR/, fn ->
        QueryBuilder.filter_to_cql(filter)
      end
    end
  end

  describe "column extraction from function-style filters" do
    test "extracts columns from __function__? structs" do
      filters = [
        %{__function__?: true, arguments: [%{left: %{name: :id}}, %{value: "query"}]}
      ]

      assert FilterValidator.validate_filters(FvxBaseFilterEmptyResource, filters) == :ok
    end

    test "extracts columns from contains/starts_with/ends_with argument maps" do
      filters = [
        %{name: :contains, arguments: [%{left: %{name: :id}}, %{value: "x"}]},
        %{name: :starts_with, arguments: [%{left: %{name: :id}}]},
        %{name: :ends_with, arguments: [%{left: %{name: :id}}]}
      ]

      assert FilterValidator.validate_filters(FvxBaseFilterEmptyResource, filters) == :ok
    end

    test "extracts columns from bare left-name filters" do
      assert FilterValidator.validate_filters(FvxBaseFilterEmptyResource, [
               %{left: %{name: :id}}
             ]) == :ok
    end

    test "extracts columns from generic name+args calls" do
      assert FilterValidator.validate_filters(FvxBaseFilterEmptyResource, [
               %{name: :trim, args: [%{left: %{name: :id}}]}
             ]) == :ok
    end

    test "raises when extracted column is not queryable" do
      assert_raise AshScylla.Error, ~r/requires a secondary index/, fn ->
        FilterValidator.validate_filters(FvxBaseFilterEmptyResource, [
          %{name: :contains, arguments: [%{left: %{name: :unknown_col}}, %{value: "x"}]}
        ])
      end
    end
  end

  describe "validate_exists_filters/2 with wrapped expressions" do
    test "recurses into expression-wrapped exists filters" do
      filters = [%{expression: %{operator: :exists, left: %{name: :id}}}]

      assert_raise AshScylla.Error, ~r/EXISTS filter references unknown column/, fn ->
        FilterValidator.validate_exists_filters(FvxNoRelationshipsResource, filters)
      end
    end
  end

  describe "validate_calculation_filters/2 expression unwrapping" do
    test "unwraps nested expression maps" do
      calculations = [%{name: :calc, type: :string, expression: %{expression: %{name: :id}}}]

      assert_raise AshScylla.Error, ~r/references unknown column/, fn ->
        FilterValidator.validate_calculation_filters(FvxBaseFilterEmptyResource, calculations)
      end
    end

    test "ignores non-reference expressions" do
      calculations = [%{name: :calc, type: :string, expression: %{literal: 1}}]

      assert FilterValidator.validate_calculation_filters(
               FvxBaseFilterEmptyResource,
               calculations
             ) == :ok
    end
  end
end
