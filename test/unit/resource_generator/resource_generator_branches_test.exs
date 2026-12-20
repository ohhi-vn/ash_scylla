defmodule AshScylla.ResourceGenerator.BranchesTest do
  @moduledoc """
  Branch-coverage tests for `AshScylla.ResourceGenerator`.

  Covers invalid attribute parsing, every atom-to-CQL type clause, the
  missing-Mix-app branch, and the string forms of the name conversions.
  """

  use ExUnit.Case, async: false

  alias AshScylla.ResourceGenerator

  @cql_types [
    {:integer, "INT"},
    {:float, "DOUBLE"},
    {:boolean, "BOOLEAN"},
    {:date, "DATE"},
    {:time, "TIME"},
    {:utc_datetime, "TIMESTAMP"},
    {:naive_datetime, "TIMESTAMP"},
    {:binary, "BLOB"},
    {:map, "MAP<TEXT, TEXT>"},
    {:list, "LIST<TEXT>"}
  ]

  describe "parse_args/1" do
    test "raises Mix.Error for an attribute without a type" do
      assert_raise Mix.Error, ~r/Invalid attribute: name/, fn ->
        ResourceGenerator.parse_args(["MyResource", "name"])
      end
    end

    test "raises Mix.Error for an attribute with an empty name" do
      assert_raise Mix.Error, ~r/Invalid attribute: :string/, fn ->
        ResourceGenerator.parse_args(["MyResource", ":string"])
      end
    end
  end

  describe "render_create_table/3 CQL types" do
    test "maps each supported attribute type to its CQL type" do
      for {type, cql} <- @cql_types do
        [table_cql | _] =
          ResourceGenerator.render_create_table("branch_table", [{:col, type}], nil)

        assert table_cql =~ "col #{cql}",
               "expected #{inspect(type)} to render as #{cql}, got: #{table_cql}"
      end
    end
  end

  describe "resource_file_path/1" do
    test "raises Mix.Error when no Mix app is configured" do
      in_fake_mix_project(fn ->
        assert_raise Mix.Error, ~r/Could not determine application name/, fn ->
          ResourceGenerator.resource_file_path(MyApp.User)
        end
      end)
    end

    test "derives the file name from a string resource name" do
      assert ResourceGenerator.resource_file_path("MyApp.User") ==
               "lib/ash_scylla/resources/user.ex"
    end
  end

  describe "render_resource/3" do
    test "accepts a string resource name for the module name" do
      output =
        ResourceGenerator.render_resource(
          "MyApp.User",
          [name: :string],
          repo_module: :"Elixir.MyApp.Repo"
        )

      assert output =~ "defmodule MyApp.User do"
      assert output =~ "repo: MyApp.Repo"
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp in_fake_mix_project(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ash_scylla_resource_generator_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)

    try do
      # No mix.exs in the directory: Mix pushes a project with `app: nil`.
      Mix.Project.in_project(nil, dir, fn _project -> fun.() end)
    after
      File.rm_rf!(dir)
    end
  end
end
