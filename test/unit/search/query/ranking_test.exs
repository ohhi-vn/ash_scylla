defmodule AshScylla.Search.Query.RankingTest do
  @moduledoc "Tests for the ranking engine."
  use ExUnit.Case, async: true

  alias AshScylla.Search.Query.Ranking

  describe "rank/2 with :tf strategy" do
    test "ranks by total term frequency" do
      results = [
        {"post1", [{"phoenix", 3}, {"elixir", 5}]},
        {"post2", [{"phoenix", 1}]},
        {"post3", [{"phoenix", 6}, {"elixir", 5}]}
      ]

      ranked = Ranking.rank(results, strategy: :tf)

      assert length(ranked) == 3

      [{id1, score1, _}, {_id2, score2, _}, {_id3, score3, _}] = ranked
      assert id1 == "post3"
      assert score1 == 11.0
      assert score1 >= score2
      assert score2 >= score3
    end

    test "handles empty input" do
      assert Ranking.rank([], strategy: :tf) == []
    end
  end

  describe "rank/2 with :tfidf strategy" do
    test "applies IDF weighting" do
      results = [
        {"post1", [{"phoenix", 3}]},
        {"post2", [{"phoenix", 1}]}
      ]

      ranked =
        Ranking.rank(results,
          strategy: :tfidf,
          total_docs: 100,
          doc_freqs: %{"phoenix" => 10}
        )

      assert length(ranked) == 2
      [{_, score1, _}, {_, score2, _}] = ranked
      assert score1 > score2
    end
  end

  describe "rank/2 with :bm25 strategy" do
    test "applies BM25 scoring" do
      results = [
        {"post1", [{"phoenix", 3}]},
        {"post2", [{"phoenix", 1}]}
      ]

      ranked =
        Ranking.rank(results,
          strategy: :bm25,
          total_docs: 100,
          doc_freqs: %{"phoenix" => 10},
          avg_doc_length: 5.0
        )

      assert length(ranked) == 2
      [{_, score1, _}, {_, score2, _}] = ranked
      assert score1 > score2
    end
  end

  describe "phrase adjacency" do
    @bigram "phoenix" <> <<0x1F>> <> "framework"

    defp phrase_results do
      [
        {"scattered", [{"framework", 1}, {"phoenix", 1}]},
        {"adjacent", [{"framework", 1}, {"phoenix", 1}, {@bigram, 1}]}
      ]
    end

    defp stats_opts do
      [total_docs: 100, doc_freqs: %{"phoenix" => 5, "framework" => 5}, avg_doc_length: 4.0]
    end

    test "adjacent in-order matches outrank scattered ones with :tfidf" do
      ranked = Ranking.rank(phrase_results(), [strategy: :tfidf] ++ stats_opts())
      assert [{first_id, _, _} | _] = ranked
      assert first_id == "adjacent"
    end

    test "adjacent in-order matches outrank scattered ones with :bm25" do
      ranked = Ranking.rank(phrase_results(), [strategy: :bm25] ++ stats_opts())
      assert [{first_id, _, _} | _] = ranked
      assert first_id == "adjacent"
    end

    test "adjacent in-order matches outrank scattered ones with :tf" do
      ranked = Ranking.rank(phrase_results(), strategy: :tf)
      assert [{first_id, _, _} | _] = ranked
      assert first_id == "adjacent"
    end

    test "equal term frequencies give equal scores when no phrase matched" do
      ranked =
        Ranking.rank(
          [{"a", [{"framework", 1}, {"phoenix", 1}]}, {"b", [{"framework", 1}, {"phoenix", 1}]}],
          [strategy: :tfidf] ++ stats_opts()
        )

      assert [{_, score_a, _}, {_, score_b, _}] = ranked
      assert score_a == score_b
    end

    test "bigram score scales with the IDF of its constituent terms" do
      rare =
        Ranking.rank(
          [{"doc", [{"framework", 1}, {"phoenix", 1}, {@bigram, 1}]}],
          strategy: :tfidf,
          total_docs: 100,
          doc_freqs: %{"phoenix" => 1, "framework" => 1}
        )

      common =
        Ranking.rank(
          [{"doc", [{"framework", 1}, {"phoenix", 1}, {@bigram, 1}]}],
          strategy: :tfidf,
          total_docs: 100,
          doc_freqs: %{"phoenix" => 50, "framework" => 50}
        )

      [{_, rare_score, _}] = rare
      [{_, common_score, _}] = common
      assert rare_score > common_score
    end
  end

  describe "idf/2" do
    test "computes IDF correctly" do
      assert Ranking.idf(100, 10) > 0.0
      assert Ranking.idf(100, 100) < Ranking.idf(100, 10)
    end

    test "returns 0 for edge cases" do
      assert Ranking.idf(0, 10) == 0.0
      assert Ranking.idf(100, 0) == 0.0
    end
  end
end
