defmodule AshScylla.Search.Indexer.UpdaterTest do
  use ExUnit.Case, async: true

  alias AshScylla.Search.Indexer.Updater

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

  describe "apply_diff/7" do
    test "no-op when nothing changes" do
      assert Updater.apply_diff(CaptureRepo, "ks", @uuid, [], [], %{}, %{}) == :ok
      refute_received {:cql, _}
    end

    test "rejects invalid post_id" do
      assert {:error, _} =
               Updater.apply_diff(FailingRepo, "ks", "bad-id", [{"a", 1}], [], %{}, %{})
    end

    test "upserts changed totals in a postings batch" do
      assert Updater.apply_diff(
               CaptureRepo,
               "ks",
               @uuid,
               [{"elixir", 5}, {"run", 2}],
               [],
               %{"body" => [{"elixir", 5}]},
               %{"body" => %{"elixir" => 3}}
             ) == :ok

      assert_received {:cql, {batch_cql, []}}
      assert batch_cql =~ ~r/'elixir', \d+, #{@uuid}, 5/
      assert batch_cql =~ ~r/'run', \d+, #{@uuid}, 2/
      refute batch_cql =~ "search_post_fields"

      # Changed per-field posting is upserted in its own batch.
      assert_received {:cql, {field_batch_cql, []}}
      assert field_batch_cql =~ "search_post_field_terms"
      assert field_batch_cql =~ ~r/'body', 'elixir', \d+, #{@uuid}, 5/

      assert_received {:cql, {fields_cql, params}}
      assert fields_cql =~ "SET terms = {'elixir': 5}"
      assert [_uuid_binary = <<_::128>>, "body"] = params
    end

    test "skips unchanged per-field postings" do
      assert Updater.apply_diff(
               CaptureRepo,
               "ks",
               @uuid,
               [],
               [],
               %{"body" => [{"elixir", 3}]},
               %{"body" => %{"elixir" => 3}}
             ) == :ok

      # Only the field-row rewrite is issued: no posting batches at all.
      refute_received {:cql, {_cql, []}}
    end

    test "deletes zeroed terms and removed per-field postings with bound parameters" do
      assert Updater.apply_diff(
               CaptureRepo,
               "ks",
               @uuid,
               [],
               ["stale"],
               %{"title" => []},
               %{"title" => %{"stale" => 2}}
             ) == :ok

      assert_received {:cql, {delete_cql, [term, post_id]}}
      assert delete_cql =~ ~r/DELETE FROM .*search_post_terms/
      assert term == "stale"

      assert post_id == @uuid or
               post_id == <<85, 14, 132, 0, 226, 155, 65, 212, 167, 22, 68, 102, 85, 68, 0, 0>>

      assert_received {:cql, {field_delete_cql, [field, field_term, _uuid_binary]}}
      assert field_delete_cql =~ ~r/DELETE FROM .*search_post_field_terms/
      assert field == "title"
      assert field_term == "stale"

      assert_received {:cql, {fields_cql, [_uuid_binary = <<_::128>>, "title"]}}
      assert fields_cql =~ ~r/DELETE FROM .*search_post_fields/
    end

    test "deletes fields rows for emptied fields" do
      assert Updater.apply_diff(CaptureRepo, "ks", @uuid, [], [], %{"title" => []}, %{}) == :ok

      assert_received {:cql, {delete_cql, params}}
      assert delete_cql =~ ~r/DELETE FROM .*search_post_fields/
      assert [_uuid_binary = <<_::128>>, "title"] = params
    end

    test "returns error when the repo fails" do
      assert Updater.apply_diff(
               FailingRepo,
               "ks",
               @uuid,
               [{"a", 1}],
               [],
               %{"f" => [{"a", 1}]},
               %{"f" => %{}}
             ) == {:error, :mock_error}
    end
  end
end
