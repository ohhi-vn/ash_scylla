defmodule AshScylla.MixHelpers.BranchesTest do
  @moduledoc """
  Branch-coverage tests for `AshScylla.MixHelpers`.

  These tests cover the paths that only run under a different Mix project
  (`:app` unset, umbrella `apps_path`), the rescue clauses, and the
  non-AshScylla data-layer branch of resource detection.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias AshScylla.MixHelpers

  defmodule PlainAshResource do
    @moduledoc false
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple
  end

  describe "project_apps/0" do
    test "returns an empty list when the Mix project has no :app" do
      in_fake_mix_project(fn ->
        assert MixHelpers.project_apps() == []
      end)
    end

    test "includes umbrella child apps" do
      in_fake_umbrella_project(fn ->
        assert MixHelpers.project_apps() == [:child_one]
      end)
    end
  end

  describe "project_lib_paths/0" do
    test "returns an empty list when the Mix project has no :app" do
      in_fake_mix_project(fn ->
        assert MixHelpers.project_lib_paths() == []
      end)
    end

    test "returns the current lib plus each umbrella child lib" do
      in_fake_umbrella_project(fn ->
        assert MixHelpers.project_lib_paths() == ["apps/child_one/lib"]
      end)
    end
  end

  describe "app_name/0" do
    test "raises Mix.Error when no app is configured" do
      in_fake_mix_project(fn ->
        assert_raise Mix.Error, ~r/Could not determine application name/, fn ->
          MixHelpers.app_name()
        end
      end)
    end
  end

  describe "add_child_app_paths/0" do
    test "walks umbrella child app paths and returns :ok" do
      in_fake_umbrella_project(fn ->
        build_path = Mix.Project.build_path() |> Path.expand()
        File.mkdir_p!(Path.join(build_path, "lib/ebin"))
        File.mkdir_p!(Path.join(build_path, "lib/child_one/ebin"))

        assert MixHelpers.add_child_app_paths() == :ok
      end)
    end
  end

  describe "project_domains/0" do
    test "skips configured entries that raise while being compiled" do
      with_ash_domains([123], fn ->
        output =
          capture_io(fn ->
            assert MixHelpers.project_domains() == []
          end)

        assert output =~ "Skipping 123: could not compile module"
      end)
    end
  end

  describe "ash_domain?/1" do
    test "returns false when the argument is not a module atom" do
      assert MixHelpers.ash_domain?(123) == false
    end
  end

  describe "ash_scylla_resource?/1" do
    test "returns false for a compiled Ash resource with a different data layer" do
      assert Ash.Resource.Info.data_layer(PlainAshResource) == Ash.DataLayer.Simple
      assert MixHelpers.ash_scylla_resource?(PlainAshResource) == false
    end
  end

  describe "file_to_module/1" do
    test "returns nil when the path is not a string" do
      assert MixHelpers.file_to_module(123) == nil
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp in_fake_mix_project(fun) do
    dir = tmp_dir("empty")

    try do
      # No mix.exs in the directory: Mix pushes a project with `app: nil`.
      Mix.Project.in_project(nil, dir, fn _project -> fun.() end)
    after
      File.rm_rf!(dir)
    end
  end

  defp in_fake_umbrella_project(fun) do
    dir = tmp_dir("umbrella")
    root_app = :"fake_umbrella_#{System.unique_integer([:positive])}"
    File.mkdir_p!(Path.join(dir, "apps/child_one"))
    File.write!(Path.join(dir, "apps/child_one/mix.exs"), "# child project\n")
    write_mix_exs!(dir, apps_path: "apps", version: "0.1.0")

    try do
      Mix.Project.in_project(root_app, dir, fn _project -> fun.() end)
    after
      File.rm_rf!(dir)
    end
  end

  defp write_mix_exs!(dir, project_config) do
    module = "FakeMixProject#{System.unique_integer([:positive])}"

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule #{module} do
      use Mix.Project

      def project do
        #{inspect(project_config)}
      end
    end
    """)
  end

  defp tmp_dir(label) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ash_scylla_mix_helpers_#{label}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    dir
  end

  defp with_ash_domains(domains, fun) do
    original = Application.get_env(:ash_scylla, :ash_domains)

    Application.put_env(:ash_scylla, :ash_domains, domains)

    try do
      fun.()
    after
      if original == nil do
        Application.delete_env(:ash_scylla, :ash_domains)
      else
        Application.put_env(:ash_scylla, :ash_domains, original)
      end
    end
  end
end
