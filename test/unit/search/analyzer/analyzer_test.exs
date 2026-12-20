defmodule AshScylla.Search.AnalyzerTest do
  @moduledoc "Tests for the analyzer pipeline coordinator."
  use ExUnit.Case, async: true

  alias AshScylla.Search.Analyzer

  describe "analyze/1" do
    test "tokenizes, normalizes, and stems" do
      result = Analyzer.analyze("Running Cats are Learning Elixir")
      result_map = Map.new(result)

      assert Map.has_key?(result_map, "run")
      assert Map.has_key?(result_map, "cat")
      assert Map.has_key?(result_map, "learn")
      assert Map.has_key?(result_map, "elixir")
    end

    test "removes stop words" do
      result = Analyzer.analyze("The quick brown fox is running very fast")
      terms = Enum.map(result, &elem(&1, 0))
      refute "the" in terms
      refute "is" in terms
      refute "very" in terms
    end

    test "counts term frequencies" do
      result = Analyzer.analyze("Phoenix Phoenix Elixir")
      assert {"phoenix", 2} in result
      assert {"elixir", 1} in result
    end

    test "respects :stem option" do
      with_stem = Analyzer.analyze("running", stem: true)
      without_stem = Analyzer.analyze("running", stem: false)

      assert {"run", 1} in with_stem
      assert {"running", 1} in without_stem
    end

    test "respects :remove_stop_words option" do
      with = Analyzer.analyze("the elixir", remove_stop_words: true)
      without = Analyzer.analyze("the elixir", remove_stop_words: false)

      terms_with = Enum.map(with, &elem(&1, 0))
      terms_without = Enum.map(without, &elem(&1, 0))

      refute "the" in terms_with
      assert "the" in terms_without
    end
  end

  describe "diacritic folding" do
    test "accented and unaccented document text analyze identically" do
      assert Analyzer.analyze("café") == Analyzer.analyze("cafe")
      assert Analyzer.analyze("naïve résumé") == Analyzer.analyze("naive resume")
    end

    test "accented and unaccented queries analyze identically" do
      assert Analyzer.analyze_query("café") == Analyzer.analyze_query("cafe")
    end

    test "composed and decomposed spellings analyze identically at index and query time" do
      composed = "café"
      decomposed = "cafe\u0301"

      assert Analyzer.analyze(composed) == Analyzer.analyze(decomposed)
      assert Analyzer.analyze_query(composed) == Analyzer.analyze_query(decomposed)
    end
  end

  describe "token boundaries" do
    test "contraction matches its apostrophe-free query form" do
      assert Analyzer.analyze_query("don't") == Analyzer.analyze_query("dont")
      assert Analyzer.analyze_query("don't") == ["dont"]
      assert Analyzer.analyze("don't") == Analyzer.analyze("dont")
    end

    test "hyphenated compound is searchable by its parts" do
      document = Analyzer.analyze("state-of-the-art") |> Enum.map(&elem(&1, 0))

      for part <- ["state", "art"] do
        assert part in document
        assert Analyzer.analyze_query(part) == [part]
      end
    end

    test "numbers remain searchable" do
      assert Analyzer.analyze_query("2026") == ["2026"]
      assert {"2026", 1} in Analyzer.analyze("released 2026")
    end

    test "CJK substring query matches parts of a longer run" do
      document = Analyzer.analyze("中国人") |> Enum.map(&elem(&1, 0))

      for substring <- ["中国", "国人"] do
        assert Enum.all?(Analyzer.analyze_query(substring), &(&1 in document))
      end
    end

    test "single CJK character query matches" do
      document = Analyzer.analyze("中国人") |> Enum.map(&elem(&1, 0))

      assert Analyzer.analyze_query("国") == ["国"]
      assert "国" in document
    end
  end

  describe "analyze_with_positions/2" do
    test "returns analyzed tokens in document order, keeping duplicates" do
      assert Analyzer.analyze_with_positions("Framework phoenix framework") ==
               ["framework", "phoenix", "framework"]
    end

    test "applies the same pipeline as analyze/2" do
      text = "The Running Cats are Learning Elixir"

      assert Analyzer.analyze_with_positions(text) |> Enum.frequencies() |> Enum.sort() ==
               Analyzer.analyze(text) |> Enum.sort()
    end

    test "respects pipeline options" do
      assert Analyzer.analyze_with_positions("Running", stem: false) == ["running"]

      assert Analyzer.analyze_with_positions("The running", remove_stop_words: false) ==
               ["the", "run"]
    end
  end

  describe "analyze_query/1" do
    test "analyzes query terms for searching" do
      result = Analyzer.analyze_query("learning phoenix framework")
      assert result == ["learn", "phoenix", "framework"]
    end

    test "removes stop words from query" do
      result = Analyzer.analyze_query("the elixir is awesome")
      assert "the" not in result
      assert "is" not in result
      assert "elixir" in result
    end

    test "removes stop words regardless of casing or punctuation" do
      assert Analyzer.analyze_query("The") == []
      assert Analyzer.analyze_query("THE.") == []
      assert Analyzer.analyze_query("The Phoenix") == ["phoenix"]
    end

    test "respects :stem option" do
      assert Analyzer.analyze_query("running", stem: false) == ["running"]
      assert Analyzer.analyze_query("running", stem: true) == ["run"]
    end

    test "applies the same pipeline as document analysis" do
      text = "The Running Cats"
      analyzed = Analyzer.analyze(text)
      queried = Analyzer.analyze_query(text)

      assert Enum.map(analyzed, &elem(&1, 0)) == queried |> Enum.uniq() |> Enum.sort()
    end
  end
end
