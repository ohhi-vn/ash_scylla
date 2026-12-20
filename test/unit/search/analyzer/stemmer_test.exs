defmodule AshScylla.Search.Analyzer.StemmerTest do
  @moduledoc "Tests for the Porter stemmer."
  use ExUnit.Case, async: true

  alias AshScylla.Search.Analyzer.Stemmer

  describe "stem/1" do
    test "stems plurals" do
      assert Stemmer.stem("cats") == "cat"
    end

    test "stems -ing" do
      assert Stemmer.stem("running") == "run"
      assert Stemmer.stem("learning") == "learn"
    end

    test "stems -ed" do
      assert Stemmer.stem("jumped") == "jump"
    end

    test "handles -ies" do
      assert Stemmer.stem("ponies") == "poni"
    end

    test "handles -sses" do
      assert Stemmer.stem("caresses") == "caress"
    end

    test "stems -ly" do
      assert Stemmer.stem("easily") == "easili"
    end

    test "handles -ation" do
      assert Stemmer.stem("relational") == "relat"
    end

    test "returns short words unchanged" do
      assert Stemmer.stem("go") == "go"
      assert Stemmer.stem("be") == "be"
    end

    test "returns already-stemmed words unchanged" do
      assert Stemmer.stem("elixir") == "elixir"
      assert Stemmer.stem("phoenix") == "phoenix"
    end

    test "handles -ness" do
      assert Stemmer.stem("happiness") == "happi"
    end
  end

  describe "stem_all/1" do
    test "stems and deduplicates" do
      result = Stemmer.stem_all(["running", "runs", "runner", "cats", "cat"])
      assert "run" in result
      assert "cat" in result
      assert length(result) <= 3
    end
  end

  describe "Porter reference examples" do
    # Final stems from Martin Porter's published vocabulary/output pairs
    # (tartarus.org/martin/PorterStemmer). Words whose reference stem differs
    # only because of the documented -er extension are excluded.
    @reference [
      # step 1a: plurals
      {"cats", "cat"},
      {"blesses", "bless"},
      {"abilities", "abil"},
      # step 1b: -ed / -ing, with the post-processing fixes
      {"abandoned", "abandon"},
      {"abetting", "abet"},
      {"tanned", "tan"},
      {"aboding", "abod"},
      # step 1c: -y
      {"happy", "happi"},
      {"sky", "sky"},
      {"abbey", "abbei"},
      # step 2: double suffixes
      {"rational", "ration"},
      {"alligator", "allig"},
      {"bashfulness", "bash"},
      # step 3: -icate / -ical / -ness
      {"certificate", "certif"},
      {"comical", "comic"},
      {"aptness", "apt"},
      # step 4: deletion suffixes, including -ion after s/t
      {"abatement", "abat"},
      {"abruption", "abrupt"},
      {"barbarism", "barbar"},
      {"abortive", "abort"},
      {"anatomize", "anatom"},
      {"defensible", "defens"},
      {"dependent", "depend"},
      {"adoption", "adopt"},
      # step 5: final -e and double -l
      {"abase", "abas"},
      {"rate", "rate"},
      {"cease", "ceas"},
      {"controlling", "control"},
      {"rolling", "roll"}
    ]

    for {word, stem} <- @reference do
      test "#{word} stems to #{stem}" do
        assert Stemmer.stem(unquote(word)) == unquote(stem)
      end
    end

    test "applies the standard step 2 logi rule" do
      assert Stemmer.stem("analogi") == "analog"
    end

    test "applies the standard step 2 ization rule" do
      assert Stemmer.stem("vietnamization") == "vietnam"
    end

    test "documented -er extension conflates agent nouns with their verb" do
      assert Stemmer.stem("runner") == "run"
    end
  end

  describe "non-English terms" do
    test "pass through unstemmed" do
      assert Stemmer.stem("日本語") == "日本語"
      assert Stemmer.stem("привет") == "привет"
      assert Stemmer.stem("مرحبا") == "مرحبا"
    end
  end
end
