defmodule AshScylla.DslValidationBranchesTest do
  @moduledoc """
  Covers the compile-time validation and argument-shape branches of
  `AshScylla.DataLayer.Dsl` that the happy-path DSL tests do not reach:
  invalid option values, malformed `partition_key`/`clustering_key`
  declarations, and statements the transformers leave untouched.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias AshScylla.DataLayer.Dsl

  defp resource_source(body, extra \\ "") do
    """
    defmodule DslBranch#{System.unique_integer([:positive])} do
      use Ash.Resource, domain: nil, data_layer: AshScylla.DataLayer
      import AshScylla.DataLayer.Dsl

      scylla do
        #{body}
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:name, :string)
        attribute(:created_at, :utc_datetime)
      end

      actions do
        defaults([:read])
      end
      #{extra}
    end
    """
  end

  defp compile_resource!(body, extra \\ "") do
    modules = resource_source(body, extra) |> Code.compile_string()

    {module, _binary} =
      Enum.find(modules, fn {module, _} -> function_exported?(module, :__ash_scylla__, 1) end) ||
        List.first(modules)

    module
  end

  defp assert_compile_raise(error, message, body) do
    assert_raise error, message, fn ->
      Code.compile_string(resource_source(body))
    end
  end

  describe "scylla block validation" do
    test "an unknown option is refused and named" do
      assert_compile_raise(ArgumentError, ~r/Unknown option `:bogus_option`/, "bogus_option :x")
    end

    test "consistency with a non-atom argument is refused" do
      assert_compile_raise(
        ArgumentError,
        ~r/`consistency` option expects a consistency level/,
        ~s(consistency "one")
      )
    end

    test "pagination with more than one argument is refused" do
      assert_compile_raise(
        ArgumentError,
        ~r/`pagination` option expects a pagination mode/,
        "pagination :token, :extra"
      )
    end

    test "lwt with a non-boolean argument is refused" do
      assert_compile_raise(ArgumentError, ~r/`lwt` option expects/, "lwt :nope")
    end

    test "ttl with a non-integer argument is refused" do
      assert_compile_raise(
        ArgumentError,
        ~r/`ttl` option expects a number of seconds/,
        "ttl :nope"
      )
    end

    test "migrate with a non-boolean argument is refused" do
      assert_compile_raise(ArgumentError, ~r/`migrate` option expects/, "migrate :nope")
    end

    test "a non-statement expression in the block is ignored" do
      module = compile_resource!("System.unique_integer()")

      assert Dsl.table(module) == nil
    end

    test "a list block is walked statement by statement" do
      module = compile_resource!("[System.unique_integer()]")

      assert Dsl.table(module) == nil
    end

    test "a malformed statement is refused at compile time instead of ignored" do
      for statement <- ~w(table identity aggregate calculation preparation multitenancy
                         code_interface relationship action materialized_view) do
        {outcome, output} =
          with_io(:stderr, fn ->
            try do
              Code.compile_string(resource_source("#{statement}()"))
              :compiled
            rescue
              CompileError -> :refused
            end
          end)

        assert outcome == :refused, "#{statement}() compiled instead of being refused"
        assert output =~ "undefined function #{statement}/0"
      end
    end
  end

  describe "partition_key declaration" do
    test "stores a single column" do
      module = compile_resource!("partition_key :id")

      assert Dsl.partition_key(module) == [:id]
    end

    test "stores several columns" do
      module = compile_resource!("partition_key [:id, :name]")

      assert Dsl.partition_key(module) == [:id, :name]
    end

    test "refuses more than one argument" do
      assert_compile_raise(
        ArgumentError,
        ~r/partition_key expects one column or a list of columns/,
        "partition_key :id, :name"
      )
    end

    test "refuses a non-atom column" do
      assert_compile_raise(
        ArgumentError,
        ~r/partition_key expects one column name or a list of column names/,
        "partition_key 123"
      )
    end

    test "refuses an empty column list" do
      assert_compile_raise(
        ArgumentError,
        ~r/partition_key expects one column name or a list of column names/,
        "partition_key []"
      )
    end
  end

  describe "clustering_key declaration" do
    test "stores a single column with the default order" do
      module = compile_resource!("clustering_key :created_at")

      assert Dsl.clustering_key(module) == [%{name: :created_at, order: :asc}]
    end

    test "stores several columns with an explicit order" do
      module = compile_resource!("clustering_key [:name, :created_at], order: :desc")

      assert Dsl.clustering_key(module) == [
               %{name: :name, order: :desc},
               %{name: :created_at, order: :desc}
             ]
    end

    test "refuses a second positional argument that is not options" do
      assert_compile_raise(
        ArgumentError,
        ~r/clustering_key expects a column or a list of columns/,
        "clustering_key :id, :name"
      )
    end

    test "refuses an empty column list" do
      assert_compile_raise(
        ArgumentError,
        ~r/clustering_key expects at least one column name/,
        "clustering_key []"
      )
    end

    test "refuses a non-atom column" do
      assert_compile_raise(
        ArgumentError,
        ~r/clustering_key expects column names/,
        "clustering_key [1]"
      )
    end

    test "refuses an invalid order" do
      assert_compile_raise(
        ArgumentError,
        ~r/clustering_key order must be :asc or :desc/,
        "clustering_key :id, order: :sideways"
      )
    end
  end

  describe "setter functions" do
    test "__set_pagination__/2 refuses a mode the DSL never produces" do
      assert_raise ArgumentError, ~r/Invalid pagination mode/, fn ->
        Dsl.__set_pagination__(nil, :bogus)
      end
    end
  end

  describe "repo_attribute/1" do
    defmodule RaisingRepoAttribute do
      @moduledoc false
      def __ash_scylla_repo_attribute__, do: raise("repo attribute unavailable")
    end

    test "returns nil when the resource attribute raises" do
      assert Dsl.repo_attribute(RaisingRepoAttribute) == nil
    end
  end
end
