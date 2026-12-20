defmodule AshScylla.SearchFeaturesIntegrationTest do
  @moduledoc """
  Integration tests for the upgraded search engine: phrase adjacency and order,
  prefix expansion, field scoping and weighting, diacritic/CJK round-trips,
  and per-field posting maintenance through index, update, and delete.

  Requires a running ScyllaDB instance via SCYLLA_DIRECT. Tagged :integration
  and excluded from default test runs.
  """

  use ExUnit.Case, async: false

  alias AshScylla.DataLayer.Types
  alias AshScylla.Search
  alias AshScylla.Search.{Indexer, Storage}
  @moduletag :integration

  # Skip (rather than silently pass) when no database can be reached. The
  # reason is evaluated when this module is loaded, which is after
  # `test/test_helper.exs` has run, so the reachability probe is already
  # memoised.
  @moduletag skip: AshScylla.Test.Database.unavailable_reason()

  defmodule FeaturesRepo do
    use AshScylla.Repo, otp_app: :ash_scylla
  end

  @doc_a "550e8400-e29b-41d4-a716-446655440000"
  @doc_b "550e8400-e29b-41d4-a716-446655440001"
  @doc_c "550e8400-e29b-41d4-a716-446655440002"
  @doc_d "550e8400-e29b-41d4-a716-446655440003"

  defp direct_connect?, do: System.get_env("SCYLLA_DIRECT") != nil

  defp scylla_nodes do
    host = System.get_env("SCYLLA_HOST") || "127.0.0.1"
    port = System.get_env("SCYLLA_PORT") || "9042"
    ["#{host}:#{port}"]
  end

  defp test_keyspace, do: "ash_scylla_search_features_test"

  setup_all do
    if direct_connect?() do
      previous =
        Application.get_env(:ash_scylla, AshScylla.SearchFeaturesIntegrationTest.FeaturesRepo)

      Application.put_env(:ash_scylla, AshScylla.SearchFeaturesIntegrationTest.FeaturesRepo,
        nodes: scylla_nodes(),
        keyspace: test_keyspace(),
        connect_timeout: 15_000
      )

      on_exit(fn ->
        Application.put_env(
          :ash_scylla,
          AshScylla.SearchFeaturesIntegrationTest.FeaturesRepo,
          previous || []
        )
      end)

      case AshScylla.Connection.start_link(
             name: AshScylla.SearchFeaturesIntegrationTest.FeaturesRepo,
             nodes: scylla_nodes(),
             keyspace: test_keyspace(),
             connect_timeout: 15_000
           ) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end

      on_exit(fn ->
        AshScylla.Connection.stop(AshScylla.SearchFeaturesIntegrationTest.FeaturesRepo)
      end)

      :ok
    else
      :ok
    end
  end

  defp repo, do: AshScylla.SearchFeaturesIntegrationTest.FeaturesRepo

  setup do
    if direct_connect?() do
      {:ok, _} =
        repo().query(
          "CREATE KEYSPACE IF NOT EXISTS #{test_keyspace()} " <>
            "WITH REPLICATION = {'class': 'NetworkTopologyStrategy', 'replication_factor': 1}",
          [],
          consistency: :quorum
        )

      Storage.create_tables(repo(), test_keyspace())

      on_exit(fn ->
        repo().query("DROP KEYSPACE IF EXISTS #{test_keyspace()}", [], consistency: :quorum)
      end)

      :ok
    else
      :ok
    end
  end

  defp index(post_id, fields), do: Indexer.index(repo(), test_keyspace(), post_id, fields)

  defp search(query, opts \\ []) do
    Search.search(repo(), test_keyspace(), query, opts)
  end

  defp ids({:ok, page}), do: page.entries |> Enum.map(fn {id, _score} -> id end) |> Enum.sort()
  defp ids({:error, reason}), do: raise("search failed: #{inspect(reason)}")

  defp ordered_ids({:ok, page}), do: Enum.map(page.entries, fn {id, _score} -> id end)
  defp ordered_ids({:error, reason}), do: raise("search failed: #{inspect(reason)}")

  # ── Phrase adjacency / order ────────────────────────────────────────────

  test "phrase matches only adjacent, in-order occurrences" do
    :ok = index(@doc_a, %{title: "phoenix framework guide"})
    # Same words, reversed order.
    :ok = index(@doc_b, %{title: "framework phoenix guide"})
    # Same words, scattered.
    :ok = index(@doc_c, %{title: "phoenix distributed framework"})
    # Words split across two fields: adjacent in neither.
    :ok = index(@doc_d, %{title: "phoenix", body: "framework"})

    assert ids(search(~s("phoenix framework"))) == [@doc_a]
  end

  test "phrase search matches across fields when the pair is adjacent in one" do
    :ok = index(@doc_a, %{title: "web framework", body: "unrelated text"})
    :ok = index(@doc_b, %{title: "web", body: "framework"})

    assert ids(search(~s("web framework"))) == [@doc_a]
  end

  # ── Prefix expansion ────────────────────────────────────────────────────

  test "prefix terms match every expanded vocabulary term" do
    :ok = index(@doc_a, %{title: "elixir"})
    :ok = index(@doc_b, %{title: "elixirs"})
    :ok = index(@doc_c, %{title: "erlang"})

    assert ids(search("elix*")) == Enum.sort([@doc_a, @doc_b])
  end

  test "over-broad prefix returns the explicit expansion error" do
    :ok = index(@doc_a, %{title: "elixir"})
    :ok = index(@doc_b, %{title: "elephant"})

    assert {:error, {:prefix_expansion_limit, "el", 1}} =
             search("el*", prefix_expansion_limit: 1)
  end

  # ── Field scoping and weighting ─────────────────────────────────────────

  test "field-scoped terms read only that field" do
    :ok = index(@doc_a, %{title: "elixir", body: "erlang"})
    :ok = index(@doc_b, %{title: "erlang", body: "elixir"})

    assert ids(search("title:elixir")) == [@doc_a]
    assert ids(search("body:elixir")) == [@doc_b]
  end

  test "field-scoped phrase stays within the field" do
    :ok = index(@doc_a, %{title: "web framework"})
    :ok = index(@doc_b, %{body: "web framework"})

    assert ids(search(~s(title:"web framework"))) == [@doc_a]
  end

  test "unknown field is rejected when the field set is supplied" do
    :ok = index(@doc_a, %{title: "elixir"})

    assert {:error, {:unknown_field, "nope"}} =
             search("nope:elixir", fields: ["title", "body"])
  end

  test "field weights reorder title matches above body-only matches" do
    :ok = index(@doc_a, %{title: "elixir"})
    :ok = index(@doc_b, %{body: "elixir elixir"})

    # Body has twice the tf: without weights it outranks the title match.
    assert ordered_ids(search("elixir")) == [@doc_b, @doc_a]

    # Weighting the title ×3 flips the order.
    assert ordered_ids(search("elixir", field_weights: %{title: 3})) == [@doc_a, @doc_b]

    # A zero weight removes the title contribution entirely.
    assert ordered_ids(search("elixir", field_weights: %{title: 0})) == [@doc_b, @doc_a]
  end

  # ── Diacritics and CJK ───────────────────────────────────────────────────

  test "diacritic-insensitive matching round-trips" do
    :ok = index(@doc_a, %{title: "café résumé"})

    assert ids(search("cafe")) == [@doc_a]
    assert ids(search("resume")) == [@doc_a]
    # Decomposed query spelling matches too.
    assert ids(search(String.normalize("café", :nfd))) == [@doc_a]
  end

  test "CJK substring and single-character queries round-trip" do
    :ok = index(@doc_a, %{title: "中国人"})

    assert ids(search("中国")) == [@doc_a]
    assert ids(search("国人")) == [@doc_a]
    assert ids(search("国")) == [@doc_a]
    assert ids(search("国中")) == []
  end

  # ── Per-field posting maintenance ───────────────────────────────────────

  defp uuid_binary(post_id) do
    {:ok, binary} = Types.uuid_string_to_binary(post_id)
    binary
  end

  defp shard_list, do: Enum.map_join(0..15, ", ", &Integer.to_string/1)

  defp field_tf(field, term, post_id) do
    {:ok, %{rows: rows}} =
      repo().query_all(
        "SELECT tf FROM #{test_keyspace()}.\"search_post_field_terms\" " <>
          "WHERE field = ? AND term = ? AND shard IN (#{shard_list()}) AND post_id = ?",
        [field, term, uuid_binary(post_id)]
      )

    case rows do
      [[tf]] -> tf
      [] -> 0
    end
  end

  defp doc_tf(term, post_id) do
    {:ok, %{rows: rows}} =
      repo().query_all(
        "SELECT tf FROM #{test_keyspace()}.\"search_post_terms\" " <>
          "WHERE term = ? AND shard IN (#{shard_list()}) AND post_id = ?",
        [term, uuid_binary(post_id)]
      )

    case rows do
      [[tf]] -> tf
      [] -> 0
    end
  end

  test "per-field postings and bigrams round-trip through index, update, and delete" do
    :ok = index(@doc_a, %{title: "phoenix framework", body: "elixir guide"})

    assert field_tf("title", "phoenix", @doc_a) == 1
    assert field_tf("title", Storage.bigram("phoenix", "framework"), @doc_a) == 1
    # "guide" is stemmed to "guid" before indexing.
    assert field_tf("body", Storage.bigram("elixir", "guid"), @doc_a) == 1
    assert doc_tf(Storage.bigram("phoenix", "framework"), @doc_a) == 1

    # Bigrams are not vocabulary terms: no document-frequency rows.
    assert Storage.fetch_doc_freqs(repo(), test_keyspace(), [
             Storage.bigram("phoenix", "framework")
           ]) == {:ok, %{}}

    # Reordering flips adjacency: old bigram gone, new one present.
    :ok = Indexer.update(repo(), test_keyspace(), @doc_a, %{title: "framework phoenix"})

    assert field_tf("title", Storage.bigram("phoenix", "framework"), @doc_a) == 0
    assert field_tf("title", Storage.bigram("framework", "phoenix"), @doc_a) == 1
    assert doc_tf(Storage.bigram("phoenix", "framework"), @doc_a) == 0

    # Untouched fields keep their postings.
    assert field_tf("body", Storage.bigram("elixir", "guid"), @doc_a) == 1

    :ok = Indexer.delete(repo(), test_keyspace(), @doc_a)

    assert field_tf("title", "phoenix", @doc_a) == 0
    assert field_tf("body", Storage.bigram("elixir", "guid"), @doc_a) == 0
  end

  test "deleting one field leaves the other field's postings intact" do
    :ok = index(@doc_a, %{title: "phoenix framework", body: "phoenix framework"})

    :ok = Indexer.delete_field(repo(), test_keyspace(), @doc_a, :title)

    assert field_tf("title", "phoenix", @doc_a) == 0
    assert field_tf("body", "phoenix", @doc_a) == 1
    assert field_tf("body", Storage.bigram("phoenix", "framework"), @doc_a) == 1
    assert doc_tf("phoenix", @doc_a) == 1
  end
end
