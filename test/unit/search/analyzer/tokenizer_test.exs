defmodule AshScylla.Search.Analyzer.TokenizerTest do
  @moduledoc "Tests for the Unicode-aware tokenizer."
  use ExUnit.Case, async: true

  alias AshScylla.Search.Analyzer.Tokenizer

  describe "tokenize/1" do
    test "splits on whitespace" do
      assert Tokenizer.tokenize("Learning Elixir Phoenix Framework") ==
               ["Learning", "Elixir", "Phoenix", "Framework"]
    end

    test "strips punctuation" do
      assert Tokenizer.tokenize("Phoenix,Framework!  test-case") ==
               ["Phoenix", "Framework", "test", "case"]
    end

    test "expands CJK runs into unigrams plus overlapping bigrams" do
      assert Tokenizer.tokenize("hello 世界 测试") ==
               ["hello", "世", "界", "世界", "测", "试", "测试"]
    end

    test "a single CJK character run emits the character" do
      assert Tokenizer.tokenize("中") == ["中"]
    end

    test "a longer CJK run emits every overlapping bigram" do
      assert Tokenizer.tokenize("中国人") == ["中", "国", "人", "中国", "国人"]
    end

    test "keeps mixed-script runs together, expanding only the CJK part" do
      assert Tokenizer.tokenize("abc世界def") == ["abc", "世", "界", "世界", "def"]
    end

    test "keeps underscores within words" do
      assert Tokenizer.tokenize("hello_world test_case") == ["hello_world", "test_case"]
    end

    test "keeps internal apostrophes inside a token" do
      assert Tokenizer.tokenize("don't can’t") == ["don't", "can’t"]
    end

    test "splits hyphenated compounds" do
      assert Tokenizer.tokenize("state-of-the-art") == ["state", "of", "the", "art"]
    end

    test "retains numbers" do
      assert Tokenizer.tokenize("elixir 2026 release") == ["elixir", "2026", "release"]
    end

    test "returns empty list for empty string" do
      assert Tokenizer.tokenize("") == []
    end

    test "returns empty list for punctuation only" do
      assert Tokenizer.tokenize("!!! ??? ---") == []
    end
  end

  describe "tokenize/2 with options" do
    test "filters by min_length" do
      assert Tokenizer.tokenize("a bb ccc dddd", min_length: 3) == ["ccc", "dddd"]
    end
  end
end
