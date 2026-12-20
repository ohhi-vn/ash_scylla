defmodule AshScylla.DataLayer.ExtensionDelegatesTest do
  @moduledoc """
  Covers the `Ash.Extension` callbacks `AshScylla.DataLayer` forwards to
  `AshScylla.Extension`, and the `calculate/3` callback's error handling.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias AshScylla.DataLayer

  defp result_of(fun) do
    {result, _output} = with_io(fun)
    result
  end

  describe "Ash.Extension callbacks" do
    test "codegen/1 delegates to the migration generator" do
      assert result_of(fn -> DataLayer.codegen(["--dry-run", "--dev"]) end) ==
               result_of(fn -> AshScylla.Extension.codegen(["--dry-run", "--dev"]) end)
    end

    test "setup/1 delegates" do
      assert result_of(fn -> DataLayer.setup(["--dry-run"]) end) ==
               result_of(fn -> AshScylla.Extension.setup(["--dry-run"]) end)
    end

    test "migrate/1 delegates" do
      assert result_of(fn -> DataLayer.migrate(["--dry-run"]) end) ==
               result_of(fn -> AshScylla.Extension.migrate(["--dry-run"]) end)
    end

    test "reset/1 delegates" do
      assert result_of(fn -> DataLayer.reset(["--dry-run"]) end) ==
               result_of(fn -> AshScylla.Extension.reset(["--dry-run"]) end)
    end

    test "rollback/1 delegates" do
      assert result_of(fn -> DataLayer.rollback(["--dry-run"]) end) ==
               result_of(fn -> AshScylla.Extension.rollback(["--dry-run"]) end)
    end

    test "tear_down/1 delegates" do
      assert result_of(fn -> DataLayer.tear_down(["--dry-run"]) end) ==
               result_of(fn -> AshScylla.Extension.tear_down(["--dry-run"]) end)
    end
  end

  describe "calculate/3" do
    test "evaluates expressions in Elixir and returns their values in order" do
      assert DataLayer.calculate(AshScylla.TestResource, [1 + 1, 3], %{}) == {:ok, [2, 3]}
    end

    test "returns an error instead of raising when an expression cannot be evaluated" do
      assert {:error, _reason} =
               DataLayer.calculate(
                 AshScylla.TestResource,
                 [%Ash.Query.Ref{attribute: :nope}],
                 %{}
               )
    end

    test "stops at the first failing expression" do
      assert {:error, _reason} =
               DataLayer.calculate(
                 AshScylla.TestResource,
                 [1, %Ash.Query.Ref{attribute: :nope}, 3],
                 %{}
               )
    end
  end
end
