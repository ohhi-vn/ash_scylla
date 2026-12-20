defmodule AshScylla.Search.Query.Parser do
  @moduledoc """
  Parses user search queries.

  Handles:
    * Simple word queries: `learning phoenix`
    * AND queries: `learning AND phoenix` or implicit AND between words
    * OR queries: `learning OR phoenix`
    * NOT queries: `phoenix NOT framework`
    * Exclusion prefix: `phoenix -framework` (same as `NOT`)
    * Phrase queries: `"phoenix framework"` (matched by adjacency when the
      index carries phrase bigrams — see `AshScylla.Search.Query.Planner`)
    * Parenthesized groups: `(elixir OR erlang) AND beam`
    * Negated phrases and groups: `elixir NOT "web framework"`, `elixir -(java OR scala)`
    * Prefix terms: `elix*`
    * Field-scoped terms and phrases: `title:elixir`, `title:"web framework"`

  Precedence is `NOT` > `AND` (explicit or implicit) > `OR`.

  Returns a parsed query structure representing the boolean logic. Dangling
  operators are tolerated: `elixir OR` parses like `elixir`, `a NOT` like `a`.

  ## Known fields

  Field scoping is only validated against the indexed field set when the
  caller provides it:

      Parser.parse("title:elixir", fields: ["title", "body"])

  Without `:fields`, any syntactically valid field name is accepted and an
  unknown field simply matches nothing at execution time.
  """

  defmodule Term do
    @moduledoc false
    defstruct [:word]
    @type t :: %__MODULE__{word: String.t()}
  end

  defmodule Prefix do
    @moduledoc false
    defstruct [:word]
    @type t :: %__MODULE__{word: String.t()}
  end

  defmodule Phrase do
    @moduledoc false
    defstruct [:words]
    @type t :: %__MODULE__{words: [String.t()]}
  end

  defmodule Group do
    @moduledoc false
    defstruct [:terms, :op]
    @type t :: %__MODULE__{terms: [term()], op: :and | :or}
  end

  defmodule NotExpr do
    @moduledoc false
    defstruct [:term]
    @type t :: %__MODULE__{term: term()}
  end

  defmodule FieldScoped do
    @moduledoc false
    defstruct [:field, :node]
    @type t :: %__MODULE__{field: String.t(), node: term()}
  end

  @type ast_node ::
          Term.t() | Prefix.t() | Phrase.t() | Group.t() | NotExpr.t() | FieldScoped.t()

  @doc """
  Parses a query string into a structured representation.

  ## Options

    * `:fields` — the indexed field names; when given, scoping to any other
      field returns `{:error, {:unknown_field, name}}`

  ## Examples

      iex> Parser.parse("learning phoenix")
      {:ok, %Group{terms: [%Term{word: "learning"}, %Term{word: "phoenix"}], op: :and}}

      iex> Parser.parse("elixir OR phoenix")
      {:ok, %Group{terms: [%Group{terms: [%Term{word: "elixir"}], op: :and}, %Group{terms: [%Term{word: "phoenix"}], op: :and}], op: :or}}

      iex> Parser.parse("phoenix NOT framework")
      {:ok, %Group{terms: [%Term{word: "phoenix"}, %NotExpr{term: %Term{word: "framework"}}], op: :and}}

      iex> Parser.parse("(elixir OR erlang) AND beam")
      {:ok, %Group{terms: [%Group{terms: [%Group{terms: [%Term{word: "elixir"}], op: :and}, %Group{terms: [%Term{word: "erlang"}], op: :and}], op: :or}, %Term{word: "beam"}], op: :and}}
  """
  @spec parse(String.t(), keyword()) :: {:ok, ast_node()} | {:error, term()}
  def parse(query, opts \\ []) when is_binary(query) do
    query = String.trim(query)

    if query == "" do
      {:error, :empty_query}
    else
      query
      |> tokenize_query()
      |> parse_or(opts)
      |> case do
        {:ok, ast, _rest} -> {:ok, ast}
        {:error, _} = error -> error
      end
    end
  end

  @spec parse!(String.t()) :: ast_node()
  def parse!(query) do
    case parse(query) do
      {:ok, ast} -> ast
      {:error, reason} -> raise ArgumentError, "Failed to parse query: #{inspect(reason)}"
    end
  end

  # ── Lexer ────────────────────────────────────────────────────────────────
  #
  # Tokens: :lparen, :rparen, :and, :or, :not, :minus, {:phrase, text},
  # {:word, text}, {:field, name}. Field scoping is split here so
  # `title:"web framework"` becomes a field token followed by a phrase token.

  @chunk_pattern ~r/\s*(\(|\)|"([^"]*)"|[^\s()"]+)/u

  defp tokenize_query(query) do
    tokens =
      @chunk_pattern
      |> Regex.scan(query)
      |> Enum.flat_map(fn
        [_, "(" <> _ | _] -> [:lparen]
        [_, ")" <> _ | _] -> [:rparen]
        [_, "\"" <> _, phrase] -> [{:phrase, phrase}]
        [_, chunk | _] -> classify_chunk(chunk)
      end)

    normalize_minus(tokens)
  end

  # A `-` negates the primary that follows; when nothing can follow (end of
  # query, or another operator) it is kept as an ordinary word, preserving the
  # historical tolerance for a bare minus.
  defp normalize_minus(tokens) do
    tokens
    |> Enum.with_index()
    |> Enum.map(fn
      {:minus, index} ->
        case Enum.at(tokens, index + 1) do
          next when is_tuple(next) -> :minus
          :lparen -> :minus
          _ -> {:word, "-"}
        end

      {token, _index} ->
        token
    end)
  end

  defp classify_chunk(chunk) do
    case String.upcase(chunk) do
      "AND" -> [:and]
      "OR" -> [:or]
      "NOT" -> [:not]
      _ -> classify_word(chunk)
    end
  end

  # `-` negates the primary that follows (a term, phrase, or group);
  # normalize_minus/1 turns a dangling one back into a word.
  defp classify_word("-"), do: [:minus]

  defp classify_word("-" <> rest), do: [:minus | classify_value(rest)]

  defp classify_word(chunk), do: classify_value(chunk)

  defp classify_value(chunk) do
    case String.split(chunk, ":", parts: 2) do
      [field, ""] ->
        if field_name?(field), do: [{:field, field}], else: [{:word, chunk}]

      [field, value] ->
        if field_name?(field) do
          [{:field, field} | classify_value(value)]
        else
          [{:word, chunk}]
        end

      [word] ->
        [{:word, word}]
    end
  end

  defp field_name?(name), do: String.match?(name, ~r/^[A-Za-z_][A-Za-z0-9_-]*$/)

  # ── Parser ───────────────────────────────────────────────────────────────
  #
  # Recursive descent over the token stream, returning
  # `{:ok, ast, rest_tokens}` or `{:error, reason}`:
  #
  #   or_expr  := and_expr (OR and_expr)*
  #   and_expr := unary ((AND)? unary)*
  #   unary    := (NOT | '-') primary | primary
  #   primary  := '(' or_expr ')' | phrase | field ':' primary | word

  defp parse_or(tokens, opts) do
    with {:ok, first, rest} <- parse_and(tokens, opts) do
      collect_or(rest, [first], opts)
    end
  end

  defp collect_or([:or | rest], branches, opts) do
    case rest do
      # Dangling OR: nothing left to add as another branch.
      [] ->
        {:ok, or_group(branches), []}

      [:rparen | _] ->
        {:ok, or_group(branches), rest}

      _ ->
        with {:ok, branch, rest} <- parse_and(rest, opts) do
          collect_or(rest, branches ++ [branch], opts)
        end
    end
  end

  defp collect_or(rest, branches, _opts), do: {:ok, or_group(branches), rest}

  defp or_group([single]), do: single
  defp or_group(branches), do: %Group{terms: branches, op: :or}

  defp parse_and(tokens, opts) do
    tokens
    |> skip_leading_operators()
    |> parse_and_terms([], opts)
  end

  # A leading AND/OR has no left operand; tolerate it.
  defp skip_leading_operators([op | rest]) when op in [:and, :or],
    do: skip_leading_operators(rest)

  defp skip_leading_operators(tokens), do: tokens

  defp parse_and_terms([], acc, _opts), do: {:ok, and_group(acc), []}
  defp parse_and_terms([:rparen | _] = rest, acc, _opts), do: {:ok, and_group(acc), rest}
  defp parse_and_terms([:or | _] = rest, acc, _opts), do: {:ok, and_group(acc), rest}

  # Explicit AND between terms; a dangling one is simply skipped.
  defp parse_and_terms([:and | rest], acc, opts), do: parse_and_terms(rest, acc, opts)

  defp parse_and_terms([op | rest], acc, opts) when op in [:not, :minus] do
    case rest do
      # A dangling NOT/- has nothing to negate: drop it.
      [] ->
        {:ok, and_group(acc), []}

      [:and | rest] ->
        parse_and_terms(rest, acc, opts)

      [:or | _] = rest ->
        {:ok, and_group(acc), rest}

      [:rparen | _] = rest ->
        {:ok, and_group(acc), rest}

      [:not | _] = rest ->
        parse_and_terms(rest, acc, opts)

      _ ->
        with {:ok, node, rest} <- parse_primary(rest, opts) do
          parse_and_terms(rest, add_term(acc, %NotExpr{term: node}), opts)
        end
    end
  end

  defp parse_and_terms(tokens, acc, opts) do
    with {:ok, node, rest} <- parse_primary(tokens, opts) do
      parse_and_terms(rest, add_term(acc, node), opts)
    end
  end

  defp and_group(acc), do: %Group{terms: Enum.reverse(acc), op: :and}

  defp add_term(acc, nil), do: acc
  defp add_term(acc, node), do: [node | acc]

  defp parse_primary([:lparen | rest], opts) do
    with {:ok, inner, rest} <- parse_or(rest, opts) do
      case rest do
        # Unbalanced opening paren: tolerate the missing close.
        [:rparen | rest] -> {:ok, inner, rest}
        _ -> {:ok, inner, rest}
      end
    end
  end

  defp parse_primary([{:phrase, text} | rest], _opts) do
    {:ok, %Phrase{words: String.split(text)}, rest}
  end

  defp parse_primary([{:field, name} | rest], opts) do
    case rest do
      # A field with no value: keep the raw text as an ordinary term.
      [] ->
        {:ok, %Term{word: name <> ":"}, []}

      [next | _] when next in [:and, :or, :not, :minus, :rparen] ->
        {:ok, %Term{word: name <> ":"}, rest}

      _ ->
        with :ok <- validate_field(name, opts),
             {:ok, node, rest} <- parse_primary(rest, opts) do
          {:ok, %FieldScoped{field: name, node: node}, rest}
        end
    end
  end

  defp parse_primary([{:word, text} | rest], _opts) do
    {:ok, word_node(text), rest}
  end

  # Stray closing paren or operator: skip it rather than crash.
  defp parse_primary([:rparen | rest], opts), do: parse_primary(rest, opts)
  defp parse_primary([:and | rest], opts), do: parse_primary(rest, opts)
  defp parse_primary([], _opts), do: {:ok, nil, []}

  defp word_node("*"), do: %Term{word: "*"}

  defp word_node(text) do
    case String.trim_trailing(text, "*") do
      "" -> %Term{word: text}
      prefix when prefix != text -> %Prefix{word: prefix}
      _ -> %Term{word: text}
    end
  end

  defp validate_field(name, opts) do
    case Keyword.fetch(opts, :fields) do
      {:ok, fields} when is_list(fields) ->
        if Enum.any?(fields, &(to_string(&1) == name)),
          do: :ok,
          else: {:error, {:unknown_field, name}}

      _ ->
        :ok
    end
  end
end
