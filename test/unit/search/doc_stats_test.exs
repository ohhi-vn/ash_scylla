defmodule AshScylla.Search.DocStatsTest do
  @moduledoc "Tests for document statistics maintenance."
  use ExUnit.Case, async: true

  alias AshScylla.Search.DocStats

  @uuid "550e8400-e29b-41d4-a716-446655440000"

  defmodule CaptureRepo do
    def query(cql, params) do
      send(self(), {:cql, {cql, params}})
      {:ok, %{rows: []}}
    end
  end

  defmodule FailingRepo do
    def query(_cql, _params), do: {:error, :mock_error}
  end

  describe "record_document/4" do
    test "rejects invalid post_id" do
      assert {:error, _} = DocStats.record_document(FailingRepo, "ks", "not-a-uuid", [])
    end

    test "bumps total_docs, df per term, and doc length in one batch" do
      assert DocStats.record_document(CaptureRepo, "ks", @uuid, [
               {"elixir", 3},
               {"phoenix", 2}
             ]) == :ok

      assert_received {:cql, {cql, []}}
      assert cql =~ "BEGIN UNLOGGED BATCH"

      assert cql =~ "scope = 'global' AND key = 'total_docs'"
      assert cql =~ ~r/count = count \+ 1 WHERE scope = 'global'/
      assert cql =~ ~r/count = count \+ 5 WHERE scope = 'doc'/
      assert cql =~ ~r/count = count \+ 1 .*'elixir'/
      assert cql =~ ~r/count = count \+ 1 .*'phoenix'/
    end

    test "escapes term keys" do
      assert DocStats.record_document(CaptureRepo, "ks", @uuid, [{"o'brien", 1}]) == :ok

      assert_received {:cql, {cql, []}}
      assert cql =~ "o''brien"
    end

    test "propagates repo errors" do
      assert DocStats.record_document(FailingRepo, "ks", @uuid, [{"elixir", 1}]) ==
               {:error, :mock_error}
    end
  end

  describe "apply_update/5" do
    test "applies df deltas and length delta" do
      assert DocStats.apply_update(CaptureRepo, "ks", @uuid, [{"gone", -1}, {"new", 1}], -2) ==
               :ok

      assert_received {:cql, {cql, []}}
      assert cql =~ ~r/count = count \+ -1 .*'gone'/
      assert cql =~ ~r/count = count \+ 1 .*'new'/
      assert cql =~ ~r/count = count \+ -2 WHERE scope = 'doc'/
    end

    test "omits doc update when length delta is zero" do
      assert DocStats.apply_update(CaptureRepo, "ks", @uuid, [{"elixir", 1}], 0) == :ok

      assert_received {:cql, {cql, []}}
      refute cql =~ "scope = \"doc\""
    end

    test "no query when there is nothing to apply" do
      assert DocStats.apply_update(CaptureRepo, "ks", @uuid, [], 0) == :ok
      refute_received {:cql, _}
    end
  end

  describe "remove_document/4" do
    test "decrements total_docs, dfs, and doc length" do
      assert DocStats.remove_document(CaptureRepo, "ks", @uuid, [{"elixir", 4}]) == :ok

      assert_received {:cql, {cql, []}}
      assert cql =~ ~r/count = count \+ -1 WHERE scope = 'global'/
      assert cql =~ ~r/count = count \+ -4 WHERE scope = 'doc'/
      assert cql =~ ~r/count = count \+ -1 .*'elixir'/
    end
  end
end
