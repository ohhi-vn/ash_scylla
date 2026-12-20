defmodule AshScylla.Search.Query.ParserDanglingTest do
  @moduledoc """
  The parser must tolerate dangling boolean operators instead of crashing.
  """

  use ExUnit.Case, async: true

  alias AshScylla.Search.Query.Parser

  describe "dangling operators" do
    test "a trailing NOT is dropped" do
      assert {:ok, ast} = Parser.parse("elixir NOT")
      assert {:ok, expected} = Parser.parse("elixir")
      assert ast == expected
    end

    test "a trailing NOT before AND is dropped" do
      assert {:ok, ast} = Parser.parse("hello NOT AND world")

      assert %Parser.Group{
               terms: [%Parser.Term{word: "hello"}, %Parser.Term{word: "world"}],
               op: :and
             } = ast
    end

    test "a dangling NOT inside an OR branch is dropped" do
      assert {:ok, ast} = Parser.parse("elixir OR phoenix NOT")
      assert %{op: :or} = ast

      assert {:ok, expected} = Parser.parse("elixir OR phoenix")
      assert ast == expected
    end

    test "parse!/1 does not raise on dangling operators" do
      assert %Parser.Group{} = Parser.parse!("a NOT OR b NOT")
    end
  end

  describe "token edge cases" do
    test "a dangling OR before a closing paren is tolerated" do
      assert {:ok, ast} = Parser.parse("elixir OR )")
      assert {:ok, expected} = Parser.parse("elixir")
      assert ast == expected
    end

    test "a leading AND is skipped" do
      assert {:ok, ast} = Parser.parse("AND elixir")
      assert {:ok, expected} = Parser.parse("elixir")
      assert ast == expected
    end

    test "NOT before a closing paren is dropped" do
      assert {:ok, ast} = Parser.parse("elixir NOT )")
      assert {:ok, expected} = Parser.parse("elixir")
      assert ast == expected
    end

    test "a repeated NOT is treated as one negation" do
      assert {:ok, ast} = Parser.parse("NOT NOT elixir")
      assert {:ok, expected} = Parser.parse("NOT elixir")
      assert ast == expected
    end

    test "a field followed by an operator keeps the raw field text as a term" do
      assert {:ok, ast} = Parser.parse("title: AND elixir")

      assert %Parser.Group{
               terms: [%Parser.Term{word: "title:"}, %Parser.Term{word: "elixir"}]
             } = ast
    end

    test "a bare run of stars is a term, not an empty prefix" do
      assert {:ok, ast} = Parser.parse("**")
      assert %Parser.Group{terms: [%Parser.Term{word: "**"}]} = ast
    end
  end
end
