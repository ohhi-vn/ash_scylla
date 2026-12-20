defmodule AshScylla.PropertyInvariantsTest do
  @moduledoc """
  Property-based invariants for the pure helpers: what must hold for every
  input, not only for the examples the unit tests picked.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshScylla.DataLayer.Pagination
  alias AshScylla.DataLayer.QueryBuilder
  alias AshScylla.DataLayer.Types
  alias AshScylla.Identifier

  defp identifier do
    gen all(
          head <- string([?a..?z, ?A..?Z, ?_], length: 1),
          tail <- string([?a..?z, ?A..?Z, ?_, ?0..?9], max_length: 20)
        ) do
      head <> tail
    end
  end

  property "page tokens round-trip any binary" do
    check all(state <- binary(max_length: 4096)) do
      assert state
             |> Pagination.encode_page_token()
             |> Pagination.decode_page_token() == {:ok, state}
    end
  end

  property "a 16-byte uuid binary decodes to a string that re-encodes to itself" do
    check all(binary <- binary(length: 16)) do
      assert {:ok, string} = Types.uuid_binary_to_string(binary)
      assert Types.uuid_string_to_binary(string) == {:ok, binary}
    end
  end

  property "a valid identifier survives sanitization unchanged" do
    check all(name <- identifier()) do
      assert {:ok, _} = Identifier.validate(name)
      assert Identifier.sanitize!(name) == name
    end
  end

  property "quoting an identifier only adds quotes" do
    check all(name <- identifier()) do
      quoted = Identifier.quote_name(name)
      assert quoted == name or quoted == ~s("#{name}")
    end
  end

  property "an IN filter has one placeholder and one param per value" do
    check all(values <- list_of(integer(), min_length: 1, max_length: 50)) do
      filter = %{operator: :in, left: %{name: :age}, right: %{value: values}}
      {cql, params} = QueryBuilder.filter_to_cql(filter, MapSet.new(), %{})

      assert length(params) == length(values)
      assert length(String.split(cql, "?")) - 1 == length(values)
    end
  end

  property "every ANDed equality contributes exactly one clause and one param" do
    check all(
            pairs <- list_of({member_of([:a, :b, :c]), integer()}, min_length: 1, max_length: 20)
          ) do
      filters =
        for {column, value} <- pairs do
          %{operator: :eq, left: %{name: column}, right: %{value: value}}
        end

      assert {:ok, {cql, params}} = QueryBuilder.build_where_clause(filters, MapSet.new(), %{})
      assert length(params) == length(pairs)
      assert length(String.split(cql, " AND ")) == length(pairs)
    end
  end
end
