defmodule AshScylla.Search.Analyzer.Normalizer do
  @moduledoc """
  Text normalization for the search pipeline.

  Handles:
    * Lowercasing (Unicode-aware via `String.downcase/2`)
    * Diacritic folding (NFKD decomposition, combining-mark removal, NFC)
    * Unicode normalization (NFC form)
    * Punctuation and special character removal

  The normalizer runs after tokenization but could also be applied to the
  full text before tokenization.
  """

  @doc """
  Normalizes a single term.

  Applies lowercase, NFC normalization, and strips surrounding punctuation.
  Returns `nil` if the term becomes empty after normalization.

  ## Examples

      iex> Normalizer.normalize_term("Phoenix!")
      "phoenix"

      iex> Normalizer.normalize_term("  ELIXIR  ")
      "elixir"

      iex> Normalizer.normalize_term("!!!")
      nil

      iex> Normalizer.normalize_term("Café")
      "cafe"
  """
  @spec normalize_term(String.t()) :: String.t() | nil
  def normalize_term(term) do
    term
    |> String.trim()
    |> String.downcase()
    |> fold_diacritics()
    |> strip_punctuation()
    |> remove_apostrophes()
    |> case do
      "" -> nil
      cleaned -> cleaned
    end
  end

  @doc """
  Normalizes a list of terms, removing any that normalize to `nil` or empty.
  """
  @spec normalize_terms([String.t()]) :: [String.t()]
  def normalize_terms(terms) do
    terms
    |> Enum.map(&normalize_term/1)
    |> Enum.reject(&is_nil/1)
  end

  # Folds accented letters to their base form so canonically equivalent
  # spellings (composed vs decomposed) and accented vs unaccented queries
  # produce the same term: NFKD decomposition separates the base letter from
  # its combining marks, the marks are stripped, and the result is recomposed.
  #
  # ASCII text cannot carry combining marks (and its NFKD form is itself), so
  # the common case skips the normalize/strip/normalize round trip.
  defp fold_diacritics(text) do
    if ascii_only?(text) do
      text
    else
      text
      |> String.normalize(:nfkd)
      |> String.replace(~r/\p{Mn}/u, "")
      |> String.normalize(:nfc)
    end
  end

  defp ascii_only?(<<>>), do: true
  defp ascii_only?(<<byte, rest::binary>>) when byte < 128, do: ascii_only?(rest)
  defp ascii_only?(_text), do: false

  # Internal apostrophes are removed so the tokenizer's joined contraction
  # (`don't`) and the bare spelling (`dont`) produce the same term.
  defp remove_apostrophes(text), do: String.replace(text, ~r/['’]/u, "")

  defp strip_punctuation(text) do
    text
    |> String.replace(~r/^[\p{P}\p{S}]+/u, "")
    |> String.replace(~r/[\p{P}\p{S}]+$/u, "")
    |> String.trim()
  end
end
