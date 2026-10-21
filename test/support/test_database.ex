defmodule AshScylla.Test.Database do
  @moduledoc """
  Reachability helpers for the database-backed test suite.

  Historically the integration tests detected a missing database by logging a
  warning and returning from the test body. ExUnit counts that as a **pass**,
  so a whole suite of database-backed tests could report green while testing
  nothing at all.

  This module provides the two halves of the fix:

    * `unavailable_reason/0` — used as a dynamic `:skip` tag. It returns `nil`
      when a database can be reached, and a human-readable reason when one
      cannot. ExUnit then reports the test as *skipped*, with the reason
      visible in the test report, instead of as a pass.

    * `require!/1` — used inside a test body when a connection is expected.
      It raises with an actionable message instead of letting the test
      continue with a `nil` connection.

  The reachability probe is memoised for the lifetime of the VM, because it
  runs once per test module (the `:skip` tag is evaluated when the module is
  loaded) and each probe would otherwise add latency to every test file.

  ## How the target is chosen

    * When `SCYLLA_DIRECT` is set, the probe connects to the node described by
      `SCYLLA_HOST` / `SCYLLA_PORT` (or `SCYLLA_NODES`) and reports the
      database as unreachable if the connection cannot be established.

    * Otherwise the tests start their own ScyllaDB container. In that mode the
      probe only checks that a container engine is installed and responsive —
      the database itself does not exist yet at the time the `:skip` tag is
      evaluated. If the container later fails to start, that is a genuine
      infrastructure failure and `require!/1` reports it.
  """

  @default_host "127.0.0.1"
  @default_port 9042
  @probe_timeout 2_000

  @doc """
  Returns `nil` when a database is reachable, or a string explaining why one
  is not. Suitable for use as a dynamic `:skip` tag.
  """
  @spec unavailable_reason() :: String.t() | nil
  def unavailable_reason do
    case reachability() do
      :available -> nil
      {:unavailable, reason} -> reason
    end
  end

  @doc """
  Returns true when the database-backed suite can run.
  """
  @spec reachable?() :: boolean()
  def reachable? do
    reachability() == :available
  end

  @doc """
  Returns the address the suite will use, as a `"host:port"` string.
  """
  @spec target() :: String.t()
  def target do
    "#{host()}:#{port()}"
  end

  @doc """
  Asserts that a connection is available, returning it.

  Raises with an actionable message when the connection is `nil`, so that a
  missing database surfaces as a failure with a clear cause instead of a
  silently passing test.
  """
  @spec require!(term()) :: term()
  def require!(nil) do
    raise """
    A database-backed test needs a running ScyllaDB, but no connection could \
    be established.

    Start one and re-run the suite:

        SCYLLA_DIRECT=true SCYLLA_HOST=#{host()} SCYLLA_PORT=#{port()} mix test --include integration

    Or let the suite start its own container by leaving SCYLLA_DIRECT unset \
    (requires podman or docker).
    """
  end

  def require!(conn), do: conn

  @doc """
  Forces the reachability probe to run now, memoising the result.

  Called from `test/test_helper.exs` so that the probe cost is paid once,
  before any test module is loaded.

  When no database is reachable the reason is printed, so the test report
  explains why the database-backed tests are skipped. If the run was started
  with `ASH_SCYLLA_REQUIRE_DATABASE=1` the absence of a database is fatal
  instead: the run fails with a message naming the unreachable address.
  """
  @spec warmup!() :: :ok
  def warmup! do
    case reachability() do
      :available ->
        :ok

      {:unavailable, reason} ->
        if require_database?() do
          raise """
          A database is required for this run, but none could be reached.

          #{reason}

          Start ScyllaDB and re-run, for example:

              SCYLLA_DIRECT=true SCYLLA_HOST=#{host()} SCYLLA_PORT=#{port()} mix test --include integration
          """
        end

        IO.puts("""

        ┌─ AshScylla test suite ─────────────────────────────────────
        │ The database-backed tests will be SKIPPED, not passed.
        │
        │ #{reason}
        │
        │ Start ScyllaDB and re-run to execute them:
        │
        │   SCYLLA_DIRECT=true SCYLLA_HOST=#{host()} SCYLLA_PORT=#{port()} mix test --include integration
        └─────────────────────────────────────────────────────────────
        """)

        :ok
    end
  end

  @doc """
  Returns true when the run requires a database to be reachable.
  """
  @spec require_database?() :: boolean()
  def require_database? do
    System.get_env("ASH_SCYLLA_REQUIRE_DATABASE") == "1"
  end

  # ── Reachability ───────────────────────────────────────────────────────────

  defp reachability do
    case Process.get(:ash_scylla_test_db_reachability) do
      nil ->
        result = probe()
        Process.put(:ash_scylla_test_db_reachability, result)
        result

      result ->
        result
    end
  end

  defp probe do
    if direct_connect?() do
      probe_direct()
    else
      probe_container()
    end
  end

  defp probe_direct do
    address = String.to_charlist(host())
    port = port()

    # `:gen_tcp.connect/3` no longer accepts a `:timeout` option, so the
    # attempt is bounded with a task instead. Without a bound, probing an
    # unreachable host would stall the whole suite for the OS connect timeout.
    task =
      Task.async(fn ->
        try do
          case :gen_tcp.connect(address, port, [:binary, active: false]) do
            {:ok, socket} ->
              :gen_tcp.close(socket)
              :available

            {:error, reason} ->
              {:unavailable,
               "no ScyllaDB reachable at #{target()} (#{:inet.format_error(reason)})"}
          end
        catch
          kind, reason ->
            {:unavailable, "no ScyllaDB reachable at #{target()} (#{kind}: #{inspect(reason)})"}
        end
      end)

    case Task.yield(task, @probe_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:unavailable, "no ScyllaDB reachable at #{target()} (connect timed out)"}
    end
  end

  defp probe_container do
    case AshScylla.Test.ContainerEngine.ensure_running() do
      :ok ->
        # The container does not exist yet — each test file starts its own —
        # so the only thing that can be checked here is whether the suite
        # *could* start one.
        :available

      {:error, reason} ->
        {:unavailable, "no container engine available to start ScyllaDB (#{inspect(reason)})"}
    end
  end

  # ── Target resolution ──────────────────────────────────────────────────────

  defp direct_connect?, do: System.get_env("SCYLLA_DIRECT") != nil

  defp host do
    System.get_env("SCYLLA_HOST") || node_host() || @default_host
  end

  defp port do
    case System.get_env("SCYLLA_PORT") do
      nil ->
        case System.get_env("SCYLLA_NODES") do
          nil ->
            @default_port

          nodes ->
            nodes
            |> String.split(",")
            |> hd()
            |> String.split(":")
            |> List.last()
            |> String.to_integer()
        end

      value ->
        String.to_integer(value)
    end
  end

  defp node_host do
    case System.get_env("SCYLLA_NODES") do
      nil ->
        nil

      nodes ->
        nodes
        |> String.split(",")
        |> hd()
        |> String.split(":")
        |> hd()
    end
  end
end
