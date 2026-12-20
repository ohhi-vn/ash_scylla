defmodule AshScylla.Search.Analyzer.Tokenizer do
  @moduledoc """
  Unicode-aware tokenizer for the search pipeline.

  Splits text into individual tokens using Unicode word boundary rules.
  Handles:
    * Mixed scripts (Latin, CJK, etc.)
    * Punctuation stripping
    * Contiguous alphanumeric sequences as single tokens
    * Internal apostrophes kept inside a token (the normalizer removes them,
      so `don't` and `dont` analyze to the same term)
    * CJK runs expanded into unigrams plus overlapping bigrams, so CJK text is
      searchable without word segmentation
    * Emoji filtering

  Uses regex patterns that respect Unicode category properties rather
  than simple whitespace splitting.
  """

  @word_pattern ~r/[\p{L}\p{N}][\p{L}\p{N}_'’]*/u

  @doc """
  Tokenizes a text string into a list of word tokens.

  Runs of CJK characters (Han, Hiragana, Katakana, Hangul) are expanded into
  their individual characters plus every overlapping two-character unit: a
  run `甲乙丙` yields `["甲", "乙", "丙", "甲乙", "乙丙"]`. A one-character run
  yields just the character. Non-CJK text is emitted as whole tokens.

  ## Examples

      iex> Tokenizer.tokenize("Learning Elixir Phoenix Framework")
      ["Learning", "Elixir", "Phoenix", "Framework"]

      iex> Tokenizer.tokenize("Phoenix,Framework!测试")
      ["Phoenix", "Framework", "测", "试", "测试"]

      iex> Tokenizer.tokenize("hello_world test-case")
      ["hello_world", "test", "case"]

      iex> Tokenizer.tokenize("don't stop")
      ["don't", "stop"]
  """
  @spec tokenize(String.t()) :: [String.t()]
  def tokenize(text) when is_binary(text) do
    Regex.scan(@word_pattern, text)
    |> List.flatten()
    |> Enum.flat_map(&expand_cjk/1)
  end

  @doc """
  Tokenizes text and returns tokens longer than the minimum length.
  """
  @spec tokenize(String.t(), keyword()) :: [String.t()]
  def tokenize(text, opts) when is_binary(text) do
    min_length = Keyword.get(opts, :min_length, 1)

    tokenize(text)
    |> Enum.filter(&(String.length(&1) >= min_length))
  end

  # Splits a token into runs of CJK and non-CJK characters, expanding each CJK
  # run into searchable units. A token with no CJK characters is returned
  # unchanged.
  defp expand_cjk(token) do
    token
    |> String.graphemes()
    |> Enum.chunk_by(&cjk_char?/1)
    |> Enum.flat_map(fn [char | _] = run ->
      run = Enum.join(run)

      if cjk_char?(char) do
        cjk_units(run)
      else
        [run]
      end
    end)
  end

  # Unigrams plus every overlapping bigram, in order. A single-character run
  # emits only the character (there is no bigram to emit).
  defp cjk_units(run) do
    chars = String.graphemes(run)
    bigrams = chars |> Enum.chunk_every(2, 1, :discard) |> Enum.map(&Enum.join/1)
    chars ++ bigrams
  end

  defp cjk_char?(<<codepoint::utf8>>) do
    codepoint in 0x3040..0x30FF or
      codepoint in 0x3400..0x4DBF or
      codepoint in 0x4E00..0x9FFF or
      codepoint in 0xF900..0xFAFF or
      codepoint in 0x1100..0x11FF or
      codepoint in 0x3130..0x318F or
      codepoint in 0xAC00..0xD7AF or
      codepoint in 0x20000..0x2FA1F
  end

  defp cjk_char?(_char), do: false
end
