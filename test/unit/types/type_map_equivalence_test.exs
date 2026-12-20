defmodule AshScylla.TypeMapEquivalenceTest do
  @moduledoc """
  Asserts that the two Ash → CQL type maps in the library agree.

  The library used to carry two independent mappings:

    * `AshScylla.DataLayer.ash_type_to_cql/1` — used to type the values bound
      to a statement (lowercase, e.g. `"bigint"`).
    * `AshScylla.DataLayer.Types.ash_type_to_cql_type/2` — used to generate
      DDL (uppercase, e.g. `"BIGINT"`).

  They describe the same mapping, so a type that maps one way in the DDL and
  another way in the bound parameters is a bug that only shows up at runtime,
  as a marshalling error from the server ("Validation failed for type ...").

  This test pins the two maps together. It is the guard that lets the
  duplicate map be removed without changing behaviour.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer
  alias AshScylla.DataLayer.Types

  # Routes a value through a `term()`-typed helper so calls to the deprecated
  # `DataLayer.ash_type_to_cql/1` (whose delegation these tests pin) do not
  # raise deprecation warnings at compile time.
  @spec as_term(term()) :: term()
  defp as_term(value), do: value

  @types [
    # Plain atoms
    :uuid,
    :uuid_v7,
    :integer,
    :int,
    :float,
    :double,
    :boolean,
    :string,
    :text,
    :utc_datetime,
    :utc_datetime_usec,
    :naive_datetime,
    :naive_datetime_usec,
    :timestamp,
    :date,
    :time,
    :time_usec,
    :decimal,
    :binary,
    :duration,
    :ci_string,
    :atom,
    :list,
    :map,
    :set,
    :array,
    # Ash type modules
    Ash.Type.UUID,
    Ash.Type.Integer,
    Ash.Type.Float,
    Ash.Type.Double,
    Ash.Type.Boolean,
    Ash.Type.String,
    Ash.Type.DateTime,
    Ash.Type.Date,
    Ash.Type.Time,
    Ash.Type.Decimal,
    Ash.Type.Atom,
    Ash.Type.CiString,
    Ash.Type.Binary,
    Ash.Type.Duration
  ]

  @collection_types [
    {:array, :string},
    {:array, :uuid},
    {:set, :string},
    {:set, :integer},
    {:map, :string, :string},
    {:map, :string, :integer}
  ]

  describe "ash_type_to_cql/1 and Types.ash_type_to_cql_type/2 agree" do
    test "for every plain atom and Ash type module" do
      for type <- @types do
        assert equivalent?(type),
               """
               The two type maps disagree for #{inspect(type)}:

                 Types.ash_type_to_cql/1     -> #{inspect(Types.ash_type_to_cql(type))}
                 Types.ash_type_to_cql_type/2 -> #{inspect(Types.ash_type_to_cql_type(type, []))}
               """
      end
    end

    test "for every collection type" do
      for type <- @collection_types do
        assert equivalent?(type),
               """
               The two type maps disagree for #{inspect(type)}:

                 Types.ash_type_to_cql/1     -> #{inspect(Types.ash_type_to_cql(type))}
                 Types.ash_type_to_cql_type/2 -> #{inspect(Types.ash_type_to_cql_type(type, []))}
               """
      end
    end

    test "the deprecated DataLayer.ash_type_to_cql/1 still delegates to it" do
      data_layer = as_term(DataLayer)

      for type <- [:uuid, :integer, :string, {:array, :string}] do
        assert data_layer.ash_type_to_cql(type) == Types.ash_type_to_cql(type)
      end
    end
  end

  describe "the parameter type map" do
    test "is the one the data layer uses to type bound values" do
      # `resolve_attr_cql_type/1` is private, so the mapping is exercised
      # through the public `attr_cql_type_map/1`.
      map = DataLayer.attr_cql_type_map(AshScylla.TestResourceWithIndexes)

      assert is_map(map)

      for {name, cql} <- map do
        assert is_binary(cql)

        assert cql == String.downcase(cql),
               "expected a lowercase CQL type for #{name}, got #{inspect(cql)}"
      end
    end
  end

  # The two maps differ only in case: the DDL map is uppercase, the
  # parameter map is lowercase.
  defp equivalent?(type) do
    String.upcase(Types.ash_type_to_cql(type)) ==
      Types.ash_type_to_cql_type(type, [])
  end
end
