defmodule AshScylla.TestTaggingConventionTest do
  @moduledoc """
  Enforces the repository's test-tagging convention.

  A test file states whether it needs a running database by *where it lives*
  and by the `:integration` tag:

    * `test/unit/**` — must NOT be tagged `:integration`. These files run in
      the default `mix test` invocation, so a tag that excludes them silently
      removes their coverage.

    * `test/integration/**` — MUST be tagged `:integration`. These files need
      a database, so they must be excluded from the default run and included
      only by the database-backed run.

  The convention is what makes `mix test` (fast, no database) and
  `mix test --include integration` (slow, needs a database) meaningful. When
  it is violated the suite still passes — it just quietly tests less than it
  appears to, which is exactly the failure mode this test exists to prevent.
  """

  use ExUnit.Case, async: true

  @unit_dir "test/unit"
  @integration_dir "test/integration"

  describe "test/unit" do
    test "no file is tagged :integration" do
      offenders =
        @unit_dir
        |> test_files()
        |> Enum.filter(&tagged_integration?/1)
        |> Enum.map(&Path.relative_to_cwd/1)

      assert offenders == [],
             """
             These files live under #{@unit_dir} but are tagged `:integration`, \
             so they never run in the default test suite.

             Either move them to #{@integration_dir} (if they need a database) \
             or remove the tag:

             #{Enum.join(offenders, "\n")}
             """
    end
  end

  describe "skips" do
    test "no test skips without a reason" do
      offenders =
        "test"
        |> Path.join("**/*_test.exs")
        |> Path.wildcard()
        |> Enum.reject(&(&1 == @self))
        |> Enum.filter(&skips_without_reason?/1)
        |> Enum.map(&Path.relative_to_cwd/1)

      assert offenders == [],
             """
             These files skip a test or module with no reason, so the report \
             cannot say why it did not run.

             Give each skip a non-empty reason (a string, or the dynamic \
             database reason):

             #{Enum.join(offenders, "\n")}
             """
    end
  end

  describe "test/integration" do
    test "every file is tagged :integration" do
      offenders =
        @integration_dir
        |> test_files()
        |> Enum.reject(&tagged_integration?/1)
        |> Enum.map(&Path.relative_to_cwd/1)

      assert offenders == [],
             """
             These files live under #{@integration_dir} but are not tagged \
             `:integration`, so they run in the default test suite even though \
             they need a database.

             Add `@moduletag :integration` to each of them:

             #{Enum.join(offenders, "\n")}
             """
    end

    test "every file skips with a reason when no database is reachable" do
      offenders =
        @integration_dir
        |> test_files()
        |> Enum.reject(&skips_without_database?/1)
        |> Enum.map(&Path.relative_to_cwd/1)

      assert offenders == [],
             """
             These files under #{@integration_dir} do not carry the dynamic \
             `:skip` tag, so their database-backed tests would fail (or worse, \
             pass silently) when no database is reachable.

             Add:

                 @moduletag skip: AshScylla.Test.Database.unavailable_reason()

             to each of them:

             #{Enum.join(offenders, "\n")}
             """
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  # This file is excluded from the scan: it mentions the tag it checks for in
  # its own failure messages, which would otherwise make it flag itself.
  @self "test/unit/test_tagging_convention_test.exs"

  defp test_files(dir) do
    dir
    |> Path.join("**/*_test.exs")
    |> Path.wildcard()
    |> Enum.reject(&(&1 == @self))
    |> Enum.sort()
  end

  defp tagged_integration?(path) do
    path |> File.read!() |> String.contains?("@moduletag :integration")
  end

  defp skips_without_database?(path) do
    path
    |> File.read!()
    |> String.contains?("AshScylla.Test.Database.unavailable_reason()")
  end

  # A skip with no reason (`skip: true`) or an empty one (`skip: ""`).
  defp skips_without_reason?(path) do
    path
    |> File.read!()
    |> String.match?(~r/^\s*@(?:module)?tag\s+skip:\s*(?:true|"")\s*$/m)
  end
end
