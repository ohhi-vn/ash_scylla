defmodule AshScylla.DataLayer.TypesBranchesTest do
  @moduledoc """
  Branch-level coverage for `AshScylla.DataLayer.Types`: the `:udt` binding
  shortcut, a type module that reports a non-atom storage type, and the
  undashed UUID form.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer.Types

  defmodule NonAtomStorageType do
    @moduledoc false
    # A type module whose storage_type/1 does not return an atom. The resolver
    # must keep the module itself instead of feeding the value to cql_type/1.
    def storage_type(_opts), do: {:not, :an_atom}
  end

  describe "ash_type_to_cql/1" do
    test "binds :udt as lowercase text" do
      assert Types.ash_type_to_cql(:udt) == "text"
    end
  end

  describe "resolve_type/1" do
    test "keeps the module when storage_type/1 returns a non-atom" do
      assert Types.ash_type_to_cql_type(NonAtomStorageType, []) == "TEXT"
    end
  end

  describe "uuid_string_to_binary/1" do
    test "decodes the undashed 32-character hex form" do
      assert {:ok, <<_::128>>} =
               Types.uuid_string_to_binary("550e8400e29b41d4a716446655440000")

      assert Types.uuid_string_to_binary("550e8400e29b41d4a716446655440000") ==
               Types.uuid_string_to_binary("550e8400-e29b-41d4-a716-446655440000")
    end

    test "rejects a 32-character string that is not valid hex" do
      assert Types.uuid_string_to_binary(String.duplicate("z", 32)) == :error
    end
  end
end
