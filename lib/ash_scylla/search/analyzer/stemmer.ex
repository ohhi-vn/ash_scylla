defmodule AshScylla.Search.Analyzer.Stemmer do
  @moduledoc """
  Porter stemming algorithm for English.

  Reduces words to their root form:
    * "running" → "run"
    * "runner"  → "run"
    * "runs"    → "run"

  Implements the five Porter steps with the standard measure conditions:
  step 2/3 replacements require `m > 0`, step 4 deletions require `m > 1`
  (with `-ion` only removed after `s`/`t`), and step 5 applies the usual
  final-`e` and double-`l` rules.

  One deliberate extension beyond the original algorithm: step 1b also
  strips `-er`, so agent nouns ("runner") conflate with their verb forms
  ("running", "runs").

  Terms in scripts the English rules do not apply to pass through unchanged.
  """

  @doc """
  Stems a single term to its root form.

  Returns the original term unchanged if no stemming rule applies.

  ## Examples

      iex> Stemmer.stem("running")
      "run"

      iex> Stemmer.stem("runs")
      "run"

      iex> Stemmer.stem("easily")
      "easili"

      iex> Stemmer.stem("elixir")
      "elixir"
  """
  @spec stem(String.t()) :: String.t()
  def stem(word) when byte_size(word) <= 2, do: word

  def stem(word) do
    word
    |> step_1a()
    |> step_1b()
    |> step_1c()
    |> step_2()
    |> step_3()
    |> step_4()
    |> step_5a()
    |> step_5b()
  end

  @doc """
  Stems a list of terms, removing duplicates after stemming.
  """
  @spec stem_all([String.t()]) :: [String.t()]
  def stem_all(terms) do
    terms |> Enum.map(&stem/1) |> Enum.uniq()
  end

  # Step 1a: Handle plural and past participle endings
  #   sses  → ss    (caresses → caress)
  #   ies   → i     (ponies → poni)
  #   ss    → ss    (caress → caress)
  #   s     → ""    (cats → cat)

  defp step_1a(word) do
    cond do
      String.ends_with?(word, "sses") ->
        String.replace_suffix(word, "sses", "ss")

      String.ends_with?(word, "ies") ->
        String.replace_suffix(word, "ies", "i")

      String.ends_with?(word, "ss") ->
        word

      String.ends_with?(word, "s") and byte_size(word) > 2 ->
        String.replace_suffix(word, "s", "")

      true ->
        word
    end
  end

  # Step 1b: Handle -ed and -ing
  #   (m>0) eed  → ee    (feed → feed, agreed → agre)
  #   (v*)  ed   → ""    (plastered → plaster)
  #   (v*)  ing  → ""    (motoring → motor)
  #   (v*)  er   → ""    (runner → run)  [extension, not in the original]

  defp step_1b(word) do
    if String.ends_with?(word, "eed") and byte_size(word) > 3 do
      stem = String.replace_suffix(word, "eed", "")
      # (m>0) eed → ee (feed → feed, agreed → agre)
      if measure(stem) > 0, do: stem <> "ee", else: word
    else
      case matching_step_1b_suffix(word) do
        {suffix, _min_size} ->
          word |> String.replace_suffix(suffix, "") |> step_1b_extra()

        nil ->
          word
      end
    end
  end

  # Suffix rules for step 1b, checked in order: {suffix, minimum word size}.
  # Each rule also requires the resulting stem to contain a vowel:
  #   (v*) ed   → ""    (plastered → plaster)
  #   (v*) ing  → ""    (motoring → motor)
  #   (v*) er   → ""    (runner → run)
  @step_1b_suffixes [{"ed", 0}, {"ing", 4}, {"er", 3}]

  defp matching_step_1b_suffix(word) do
    Enum.find(@step_1b_suffixes, fn {suffix, min_size} ->
      byte_size(word) > min_size and String.ends_with?(word, suffix) and
        contains_vowel?(String.replace_suffix(word, suffix, ""))
    end)
  end

  defp step_1b_extra(stem) do
    cond do
      String.ends_with?(stem, "at") ->
        stem <> "e"

      String.ends_with?(stem, "bl") ->
        stem <> "e"

      String.ends_with?(stem, "iz") ->
        stem <> "e"

      double_consonant_ending?(stem) and not String.ends_with?(stem, ["l", "s", "z"]) ->
        drop_last(stem)

      measure(stem) == 1 and cvc_ending?(stem) ->
        stem <> "e"

      true ->
        stem
    end
  end

  # Step 1c: Handle -y
  #   (v*) y → i    (happy → happi)

  defp step_1c(word) do
    if String.ends_with?(word, "y") and contains_vowel?(String.replace_suffix(word, "y", "")) do
      String.replace_suffix(word, "y", "i")
    else
      word
    end
  end

  # Step 2: Handle double suffixes (all require m > 0)
  #   ational → ate   (relational → relate)
  #   tional  → tion  (conditional → condition)
  #   enci    → ence  (valenci → valence)
  #   anci    → ance  (hesitanci → hesitance)
  #   izer    → ize   (digitizer → digitize)
  #   bli     → ble   (conformabli → conformable)
  #   alli    → al    (radicalli → radical)
  #   entli   → ent   (differentli → different)
  #   eli     → e     (vileli → vile)
  #   ousli   → ous   (analogousli → analogous)
  #   ization → ize   (vietnamization → vietnamize)
  #   ation   → ate   (predication → predicate)
  #   ator    → ate   (operator → operate)
  #   alism   → al    (feudalism → feudal)
  #   iveness → ive   (decisiveness → decisive)
  #   fulness → ful   (hopefulness → hopeful)
  #   ousness → ous   (callousness → callous)
  #   aliti   → al    (formaliti → formal)
  #   iviti   → ive   (sensitiviti → sensitive)
  #   biliti  → ble   (sensibiliti → sensible)
  #   logi    → log   (analogi → analog)

  @step_2_suffixes [
    {"ational", "ate"},
    {"tional", "tion"},
    {"enci", "ence"},
    {"anci", "ance"},
    {"izer", "ize"},
    {"bli", "ble"},
    {"alli", "al"},
    {"entli", "ent"},
    {"eli", "e"},
    {"ousli", "ous"},
    {"ization", "ize"},
    {"ation", "ate"},
    {"ator", "ate"},
    {"alism", "al"},
    {"iveness", "ive"},
    {"fulness", "ful"},
    {"ousness", "ous"},
    {"aliti", "al"},
    {"iviti", "ive"},
    {"biliti", "ble"},
    {"logi", "log"}
  ]

  defp step_2(word), do: apply_suffix_rules(word, @step_2_suffixes)

  # Step 3: Handle more suffixes (all require m > 0)
  @step_3_suffixes [
    {"icate", "ic"},
    {"ative", ""},
    {"alize", "al"},
    {"iciti", "ic"},
    {"ical", "ic"},
    {"ful", ""},
    {"ness", ""}
  ]

  defp step_3(word), do: apply_suffix_rules(word, @step_3_suffixes)

  # Shared suffix-replacement rule for steps 2 and 3: only the longest
  # matching suffix is considered; if its stem has measure zero the word is
  # left unchanged (shorter suffixes are not retried).
  defp apply_suffix_rules(word, suffixes) do
    case find_matching_suffix(word, suffixes) do
      nil ->
        word

      {suffix, replacement} ->
        stem = String.replace_suffix(word, suffix, "")
        if measure(stem) > 0, do: stem <> replacement, else: word
    end
  end

  defp find_matching_suffix(word, suffixes) do
    suffixes
    |> Enum.sort_by(fn {suffix, _replacement} -> byte_size(suffix) end, :desc)
    |> Enum.find(fn {suffix, _replacement} ->
      String.ends_with?(word, suffix) and byte_size(word) > byte_size(suffix)
    end)
  end

  # Step 4: Handle deletion suffixes (all require m > 1)
  @step_4_suffixes ~w(al ance ence er ic able ible ant ement ment ent ism ate iti ous ive ize ion ou)

  defp step_4(word) do
    case find_matching_suffix(word, Enum.map(@step_4_suffixes, &{&1, nil})) do
      nil ->
        word

      {suffix, nil} ->
        stem = String.replace_suffix(word, suffix, "")

        if measure(stem) > 1 and (suffix != "ion" or String.ends_with?(stem, ["s", "t"])) do
          stem
        else
          word
        end
    end
  end

  # Step 5a: Remove final e
  #   (m>1) e → ""    (probate → probat)
  #   (m=1 and not *o) e → ""  (cease → ceas)

  defp step_5a(word) do
    if String.ends_with?(word, "e") and byte_size(word) > 2 do
      stem = String.replace_suffix(word, "e", "")
      m = measure(stem)
      if m > 1 or (m == 1 and not cvc_ending?(stem)), do: stem, else: word
    else
      word
    end
  end

  # Step 5b: Remove final double l
  #   (m>1) and (*d and *L) → remove last letter

  defp step_5b(word) do
    if measure(word) > 1 and double_consonant_ending?(word) and String.ends_with?(word, "l") do
      drop_last(word)
    else
      word
    end
  end

  # Helpers

  # m is the number of (VC) sequences in the word's consonant/vowel pattern,
  # i.e. the number of vowel→consonant boundaries: [C](VC)^m[V].
  #
  #   m("trouble") = 1   (trou-ble: only "u"→"b")
  #   m("adopt")   = 2   (a-d, o-p)
  defp measure(word) do
    chars = String.graphemes(word)

    chars
    |> Enum.with_index()
    |> Enum.reduce({0, nil}, fn {_char, i}, {count, last_type} ->
      type = if consonant?(chars, i), do: :c, else: :v
      inc = if last_type == :v and type == :c, do: 1, else: 0
      {count + inc, type}
    end)
    |> elem(0)
  end

  # Consonant test matching the reference implementation: a letter is a
  # consonant unless it is a plain vowel; `y` is a consonant at the start of a
  # word and otherwise the opposite of the preceding letter.
  defp consonant?(chars, index) do
    case Enum.at(chars, index) do
      "y" -> index == 0 or not consonant?(chars, index - 1)
      char -> not vowel_char?(char)
    end
  end

  defp vowel_char?(<<c::utf8>>) when c in ~c"aeiou", do: true
  defp vowel_char?(<<c::utf8>>) when c in ~c"AEIOU", do: true
  defp vowel_char?(_), do: false

  defp contains_vowel?(word) do
    chars = String.graphemes(word)
    Enum.with_index(chars) |> Enum.any?(fn {_char, i} -> not consonant?(chars, i) end)
  end

  defp drop_last(word), do: String.slice(word, 0, String.length(word) - 1)

  defp double_consonant_ending?(word) do
    case String.length(word) do
      len when len >= 2 ->
        chars = String.graphemes(word)
        a = Enum.at(chars, len - 2)
        b = Enum.at(chars, len - 1)
        a == b and consonant?(chars, len - 1)

      _ ->
        false
    end
  end

  defp cvc_ending?(word) do
    case String.length(word) do
      len when len >= 3 ->
        chars = String.graphemes(word)
        c = Enum.at(chars, len - 1)

        consonant?(chars, len - 3) and not consonant?(chars, len - 2) and
          consonant?(chars, len - 1) and c not in ~w(w x y)

      _ ->
        false
    end
  end
end
