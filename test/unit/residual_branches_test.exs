defmodule AshScylla.ResidualBranchesTest do
  @moduledoc """
  Covers residual branches left by the per-area suites: error propagation from
  the search index writers, Xandra page handling, empty batch building,
  task-crash wrapping, multi-codepoint graphemes, schema loading of a file that
  defines no module, migration targeting, and keyspace creation through a
  stub repo.
  """

  use ExUnit.Case, async: false

  alias AshScylla.DataLayer.Batch
  alias AshScylla.Extension
  alias AshScylla.Schema
  alias AshScylla.SchemaLoader
  alias AshScylla.Search.Analyzer.Stemmer
  alias AshScylla.Search.Analyzer.Tokenizer
  alias AshScylla.Search.Indexer.Builder
  alias AshScylla.Search.Indexer.Deleter
  alias AshScylla.Search.Indexer.Updater
  alias AshScylla.Search.Storage

  @uuid "550e8400-e29b-41d4-a716-446655440000"

  # Field maps load fine; per-field posting deletes fail.
  defmodule FieldDeleteFailRepo do
    def query("SELECT field, terms" <> _, _params),
      do: {:ok, %{rows: [["title", %{"elixir" => 1}]]}}

    def query(cql, _params) do
      if String.starts_with?(cql, "DELETE") and
           String.contains?(cql, "search_post_field_terms"),
         do: {:error, :field_posting_delete_failed},
         else: {:ok, %{rows: []}}
    end
  end

  # The per-field posting batch fails; every other statement succeeds.
  defmodule FieldBatchFailRepo do
    def query(cql, _params) do
      if String.starts_with?(cql, "BEGIN") and
           String.contains?(cql, "search_post_field_terms"),
         do: {:error, :field_posting_batch_failed},
         else: {:ok, %{rows: []}}
    end
  end

  # A Xandra result: the page struct, not a plain rows map.
  defmodule PageRepo do
    def query(_cql, _params) do
      {:ok, %Xandra.Page{content: [["title", %{"elixir" => 2}], "junk", ["body", :not_a_map]]}}
    end
  end

  # A repo that crashes while executing a batch statement.
  defmodule RaisingBatchRepo do
    def query(_cql, _params, _opts), do: raise("batch statement crashed")
  end

  # Stub repo: keyspace creation succeeds without a server.
  defmodule KeyspaceRepo do
    def keyspace, do: "residual_ks"
    def create_keyspace(_conn, _opts), do: {:ok, :created}
  end

  defmodule KeyspaceDomain do
    use Ash.Domain, otp_app: :ash_scylla, validate_config_inclusion?: false

    resources do
      resource(AshScylla.ResidualBranchesTest.KeyspaceResource)
    end
  end

  defmodule KeyspaceResource do
    use Ash.Resource,
      domain: AshScylla.ResidualBranchesTest.KeyspaceDomain,
      data_layer: AshScylla.DataLayer

    import AshScylla.DataLayer.Dsl

    scylla do
      repo(AshScylla.ResidualBranchesTest.KeyspaceRepo)
    end

    attributes do
      uuid_primary_key(:id)
    end
  end

  defmodule TargetedMigration do
    def target_resource, do: AshScylla.TestResource
    def target_domain, do: AshScylla.TestDomain
  end

  defmodule UntargetedMigration do
    def target_resource, do: nil
    def target_domain, do: nil
  end

  defmodule NoTargetCallbacksMigration do
  end

  describe "Updater.apply_diff/7 error propagation" do
    test "returns the error when a per-field posting delete fails" do
      assert Updater.apply_diff(
               FieldDeleteFailRepo,
               "ks",
               @uuid,
               [],
               [],
               %{"title" => [{"elixir", 1}]},
               %{"title" => %{"retired" => 1}}
             ) == {:error, :field_posting_delete_failed}
    end

    test "returns the error when the per-field posting batch fails" do
      assert Updater.apply_diff(
               FieldBatchFailRepo,
               "ks",
               @uuid,
               [],
               [],
               %{"title" => [{"elixir", 2}]},
               %{"title" => %{"elixir" => 1}}
             ) == {:error, :field_posting_batch_failed}
    end
  end

  describe "Deleter.delete/3 error propagation" do
    test "returns the error when a per-field posting delete fails" do
      assert Deleter.delete(FieldDeleteFailRepo, "ks", @uuid) ==
               {:error, :field_posting_delete_failed}
    end
  end

  describe "Storage" do
    test "bigram_separator/0 returns the unit separator" do
      assert Storage.bigram_separator() == <<0x1F>>
    end

    test "fetch_field_maps/3 accepts a Xandra page result" do
      assert Storage.fetch_field_maps(PageRepo, "ks", @uuid) ==
               {:ok, %{"body" => %{}, "title" => %{"elixir" => 2}}}
    end
  end

  describe "Builder" do
    test "build_postings_batch_cql/3 returns an empty batch for no terms" do
      assert Builder.build_postings_batch_cql("ks", @uuid, []) == {:ok, ""}
    end
  end

  describe "Batch.batch_insert_async/3 task crashes" do
    test "wraps a crashed chunk task in a batch_execution_failed error" do
      # The async tasks are linked; trap exits so the crash is observed as an
      # {:exit, reason} stream entry instead of killing the test process.
      Process.flag(:trap_exit, true)

      assert {:error,
              {:batch_execution_failed,
               {%RuntimeError{message: "batch statement crashed"}, stacktrace}}} =
               Batch.batch_insert_async(
                 RaisingBatchRepo,
                 [{"INSERT INTO t (id) VALUES (?)", [1]}],
                 max_concurrency: 1
               )

      assert is_list(stacktrace)
    end
  end

  describe "Stemmer.stem/1" do
    test "a two-letter stem is not treated as a CVC ending" do
      # "ape" -> step 5a removes the final e because "ap" (m = 1) is too short
      # to be a CVC ending.
      assert Stemmer.stem("ape") == "ap"
    end
  end

  describe "Tokenizer.tokenize/1" do
    test "keeps a multi-codepoint grapheme cluster intact" do
      # Decomposed Hangul jamo form one grapheme cluster made of two
      # codepoints. cjk_char?/1 only decodes single-codepoint graphemes, so
      # the cluster passes through as an ordinary token.
      decomposed = "\u1100\u1161"
      assert Tokenizer.tokenize(decomposed) == [decomposed]
    end
  end

  describe "SchemaLoader.load/1" do
    test "returns :no_module_loaded when the file defines no module" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "ash_scylla_residual_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      path = Path.join(dir, "commented_migration.exs")

      File.write!(path, """
      # defmodule Fvx.ResidualCommented#{System.unique_integer([:positive])} do
      #   use AshScylla.Schema
      # end
      """)

      assert SchemaLoader.load(path) == {:error, :no_module_loaded}
    end
  end

  describe "Extension.migrate/1 keyspace creation" do
    test "reports the keyspace as ready when the repo creates it successfully" do
      original_domains = Application.get_env(:ash_scylla, :ash_domains)
      original_shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      on_exit(fn ->
        Mix.shell(original_shell)

        if original_domains == nil do
          Application.delete_env(:ash_scylla, :ash_domains)
        else
          Application.put_env(:ash_scylla, :ash_domains, original_domains)
        end
      end)

      Application.put_env(:ash_scylla, :ash_domains, [
        AshScylla.ResidualBranchesTest.KeyspaceDomain
      ])

      assert Extension.migrate([]) == :ok
      assert_received {:mix_shell, :info, ["  Keyspace residual_ks ready."]}
    end
  end

  describe "Mix.Tasks.AshScylla.GenerateMigrations.run/1 without arguments" do
    test "rejects a nameless non-dry run" do
      root =
        Path.join(
          System.tmp_dir!(),
          "ash_scylla_generate_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(root)
      original_cwd = File.cwd!()
      File.cd!(root)

      on_exit(fn ->
        File.cd!(original_cwd)
        File.rm_rf!(root)
      end)

      assert_raise RuntimeError, ~r/Name must be provided/, fn ->
        ExUnit.CaptureIO.capture_io(fn ->
          Mix.Tasks.AshScylla.GenerateMigrations.run([])
        end)
      end
    end
  end

  describe "Schema.target/2" do
    test "uses the target resource's keyspace and reports domain and resource" do
      assert Schema.target(TargetedMigration, "fallback_ks") == %{
               keyspace: "ash_scylla_test",
               domain: AshScylla.TestDomain,
               resource: AshScylla.TestResource
             }
    end

    test "falls back to the session keyspace when the migration records no target" do
      assert Schema.target(UntargetedMigration, "fallback_ks") == %{
               keyspace: "fallback_ks",
               domain: nil,
               resource: nil
             }
    end

    test "treats a module without the target callbacks as untargeted" do
      assert Schema.target(NoTargetCallbacksMigration, "fallback_ks") == %{
               keyspace: "fallback_ks",
               domain: nil,
               resource: nil
             }
    end
  end
end
