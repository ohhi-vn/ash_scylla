defmodule AshScylla.Search.Query.ParserTest do
  @moduledoc "Tests for the query parser."
  use ExUnit.Case, async: true

  alias AshScylla.Search.Query.Parser

  describe "parse/1 - simple queries" do
    test "parses single word" do
      {:ok, ast} = Parser.parse("elixir")
      assert %Parser.Group{op: :and, terms: [%Parser.Term{word: "elixir"}]} = ast
    end

    test "parses multiple words as AND" do
      {:ok, ast} = Parser.parse("learning phoenix")

      assert %Parser.Group{
               op: :and,
               terms: [%Parser.Term{word: "learning"}, %Parser.Term{word: "phoenix"}]
             } = ast
    end

    test "parses explicit AND" do
      {:ok, ast} = Parser.parse("elixir AND phoenix")

      assert %Parser.Group{
               op: :and,
               terms: [%Parser.Term{word: "elixir"}, %Parser.Term{word: "phoenix"}]
             } = ast
    end

    test "parses OR queries" do
      {:ok, ast} = Parser.parse("elixir OR phoenix")
      assert %Parser.Group{op: :or} = ast
    end

    test "parses NOT queries" do
      {:ok, ast} = Parser.parse("phoenix NOT framework")

      assert %Parser.Group{
               op: :and,
               terms: [
                 %Parser.Term{word: "phoenix"},
                 %Parser.NotExpr{term: %Parser.Term{word: "framework"}}
               ]
             } = ast
    end

    test "parses minus prefix as exclusion" do
      {:ok, ast} = Parser.parse("phoenix -framework")

      assert %Parser.Group{
               op: :and,
               terms: [
                 %Parser.Term{word: "phoenix"},
                 %Parser.NotExpr{term: %Parser.Term{word: "framework"}}
               ]
             } = ast
    end

    test "parses minus prefix inside OR clause" do
      {:ok, ast} = Parser.parse("elixir OR phoenix -framework")

      assert %Parser.Group{op: :or} = ast

      assert [
               %Parser.Group{terms: [%Parser.Term{word: "elixir"}]},
               %Parser.Group{terms: [%Parser.Term{word: "phoenix"}, %Parser.NotExpr{}]}
             ] = ast.terms
    end

    test "bare minus is treated as a word" do
      {:ok, ast} = Parser.parse("hello -")
      assert [%Parser.Term{word: "hello"}, %Parser.Term{word: "-"}] = ast.terms
    end

    test "parses phrase queries" do
      {:ok, ast} = Parser.parse(~s("phoenix framework"))

      assert %Parser.Group{
               op: :and,
               terms: [%Parser.Phrase{words: ["phoenix", "framework"]}]
             } = ast
    end

    test "parses complex queries" do
      {:ok, ast} = Parser.parse("elixir OR phoenix NOT framework")
      assert %Parser.Group{op: :or} = ast
    end
  end

  describe "parse/1 - edge cases" do
    test "returns error for empty query" do
      assert Parser.parse("") == {:error, :empty_query}
    end

    test "returns error for whitespace-only query" do
      assert Parser.parse("   ") == {:error, :empty_query}
    end

    test "parses query with mixed case operators" do
      {:ok, ast} = Parser.parse("elixir and phoenix")
      assert %Parser.Group{op: :and} = ast
    end

    test "parses NOT with phrase" do
      {:ok, ast} = Parser.parse(~s(hello NOT "world peace"))
      assert %Parser.Group{op: :and} = ast
      assert length(ast.terms) == 2

      assert %Parser.NotExpr{term: %Parser.Phrase{words: ["world", "peace"]}} =
               Enum.at(ast.terms, 1)
    end

    test "parses explicit AND with phrases" do
      {:ok, ast} = Parser.parse(~s("hello world" AND "foo bar"))
      assert %Parser.Group{op: :and} = ast
      assert length(ast.terms) == 2
    end

    test "parses implicit AND before OR" do
      {:ok, ast} = Parser.parse("hello world OR foo")
      assert %Parser.Group{op: :or} = ast
    end

    test "parses OR with NOT inside clause" do
      {:ok, ast} = Parser.parse("hello OR world NOT foo")
      assert %Parser.Group{op: :or} = ast
    end

    test "parses multiple OR clauses" do
      {:ok, ast} = Parser.parse("a OR b OR c")
      assert %Parser.Group{op: :or} = ast
    end
  end

  describe "parse/1 - grouping and precedence" do
    test "parentheses group OR inside AND" do
      {:ok, ast} = Parser.parse("(elixir OR erlang) AND beam")

      assert %Parser.Group{
               op: :and,
               terms: [%Parser.Group{op: :or}, %Parser.Term{word: "beam"}]
             } = ast
    end

    test "AND binds tighter than OR" do
      {:ok, ast} = Parser.parse("a OR b AND c")

      assert %Parser.Group{
               op: :or,
               terms: [
                 %Parser.Group{op: :and, terms: [%Parser.Term{word: "a"}]},
                 %Parser.Group{
                   op: :and,
                   terms: [%Parser.Term{word: "b"}, %Parser.Term{word: "c"}]
                 }
               ]
             } = ast
    end

    test "NOT binds tighter than AND" do
      {:ok, ast} = Parser.parse("a AND NOT b")

      assert %Parser.Group{
               op: :and,
               terms: [%Parser.Term{word: "a"}, %Parser.NotExpr{term: %Parser.Term{word: "b"}}]
             } = ast
    end

    test "negates a phrase" do
      {:ok, ast} = Parser.parse(~s(elixir NOT "web framework"))

      assert %Parser.Group{
               op: :and,
               terms: [
                 %Parser.Term{word: "elixir"},
                 %Parser.NotExpr{term: %Parser.Phrase{words: ["web", "framework"]}}
               ]
             } = ast
    end

    test "negates a group" do
      {:ok, ast} = Parser.parse("elixir -(java OR scala)")

      assert %Parser.Group{
               op: :and,
               terms: [
                 %Parser.Term{word: "elixir"},
                 %Parser.NotExpr{term: %Parser.Group{op: :or}}
               ]
             } = ast
    end

    test "nested groups" do
      {:ok, ast} = Parser.parse("a AND (b OR (c AND d))")

      assert %Parser.Group{op: :and, terms: [%Parser.Term{word: "a"}, %Parser.Group{op: :or}]} =
               ast
    end

    test "tolerates unbalanced parentheses" do
      assert {:ok, %Parser.Group{}} = Parser.parse("(elixir")
      assert {:ok, %Parser.Group{}} = Parser.parse("elixir)")
    end

    test "tolerates dangling AND and OR" do
      assert {:ok, ast} = Parser.parse("elixir AND")
      assert {:ok, expected} = Parser.parse("elixir")
      assert ast == expected

      assert {:ok, ast} = Parser.parse("elixir OR")
      assert {:ok, expected} = Parser.parse("elixir")
      assert ast == expected
    end
  end

  describe "parse/1 - prefix terms" do
    test "parses a trailing star as a prefix" do
      {:ok, ast} = Parser.parse("elix*")
      assert %Parser.Group{terms: [%Parser.Prefix{word: "elix"}]} = ast
    end

    test "prefix inside a boolean expression" do
      {:ok, ast} = Parser.parse("elix* AND phoenix")

      assert %Parser.Group{
               op: :and,
               terms: [%Parser.Prefix{word: "elix"}, %Parser.Term{word: "phoenix"}]
             } = ast
    end

    test "a bare star stays a word" do
      {:ok, ast} = Parser.parse("*")
      assert %Parser.Group{terms: [%Parser.Term{word: "*"}]} = ast
    end
  end

  describe "parse/1 - field scoping" do
    test "parses a field-scoped term" do
      {:ok, ast} = Parser.parse("title:elixir")

      assert %Parser.Group{
               terms: [%Parser.FieldScoped{field: "title", node: %Parser.Term{word: "elixir"}}]
             } = ast
    end

    test "parses a field-scoped phrase" do
      {:ok, ast} = Parser.parse(~s(title:"web framework"))

      assert %Parser.Group{
               terms: [
                 %Parser.FieldScoped{
                   field: "title",
                   node: %Parser.Phrase{words: ["web", "framework"]}
                 }
               ]
             } = ast
    end

    test "parses a negated field scope" do
      {:ok, ast} = Parser.parse("-title:elixir")

      assert %Parser.Group{
               terms: [
                 %Parser.NotExpr{
                   term: %Parser.FieldScoped{field: "title", node: %Parser.Term{word: "elixir"}}
                 }
               ]
             } = ast
    end

    test "accepts any field when no field set is supplied" do
      assert {:ok, %Parser.Group{}} = Parser.parse("unknown_field:elixir")
    end

    test "validates against the known field set" do
      assert {:ok, %Parser.Group{}} =
               Parser.parse("title:elixir", fields: ["title", "body"])
    end

    test "rejects an unknown field when fields are known" do
      assert Parser.parse("nope:elixir", fields: ["title", "body"]) ==
               {:error, {:unknown_field, "nope"}}
    end

    test "a field with no value stays a plain word" do
      {:ok, ast} = Parser.parse("title:")
      assert %Parser.Group{terms: [%Parser.Term{word: "title:"}]} = ast
    end

    test "a field scopes a parenthesized group" do
      {:ok, ast} = Parser.parse("title:(a OR b)")

      assert %Parser.Group{
               terms: [%Parser.FieldScoped{field: "title", node: %Parser.Group{op: :or}}]
             } = ast
    end
  end

  describe "parse!/1" do
    test "parses valid query" do
      ast = Parser.parse!("hello world")
      assert %Parser.Group{} = ast
    end

    test "raises on empty query" do
      assert_raise ArgumentError, fn ->
        Parser.parse!("")
      end
    end
  end
end
