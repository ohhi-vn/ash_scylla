defmodule AshScylla.Test.TmpDir do
  @moduledoc """
  Per-test temporary directory helper.

  Several test files need a scratch directory for generated artefacts
  (migration snapshots, generated migration files, ...). When they all share a
  single directory *and* run concurrently — which they do, because the files
  use `async: true` — they race against each other: one test's setup wipes the
  directory while another test is writing into it. The symptom is intermittent
  failures that look like corrupted output rather than a concurrency bug.

  This helper hands out a directory that is unique to the calling test
  process and removes it when the test finishes.

  The directory is memoised in the process dictionary, so a single test always
  gets the same path no matter how many times it asks for it. ExUnit runs a
  test's `setup` callback and the test body in the same process, so a test can
  safely ask for the directory from its setup and use it in its body.
  """

  @base "tmp/test_dirs"

  @doc """
  Returns the unique temporary directory for the calling test, creating it if
  it does not exist yet.

  `subdir` optionally narrows the result to a subdirectory of that directory,
  which is also created.
  """
  @spec path(String.t() | nil) :: String.t()
  def path(subdir \\ nil) do
    dir =
      case subdir do
        nil -> root()
        sub -> Path.join(root(), sub)
      end

    File.mkdir_p!(dir)
    dir
  end

  @doc """
  Returns the unique temporary directory for the calling test, creating it if
  it does not exist yet.
  """
  @spec root() :: String.t()
  def root do
    case Process.get(:ash_scylla_test_tmp_dir) do
      nil ->
        dir = Path.join(@base, "t#{System.unique_integer([:positive])}")
        File.rm_rf!(dir)
        File.mkdir_p!(dir)
        Process.put(:ash_scylla_test_tmp_dir, dir)
        ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
        dir

      dir ->
        dir
    end
  end
end
