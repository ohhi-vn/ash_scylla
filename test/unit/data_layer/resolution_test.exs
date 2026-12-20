defmodule AshScylla.DataLayer.ResolutionTest do
  @moduledoc """
  Covers the resolution fallbacks of `AshScylla.DataLayer.Resolution`: default
  arities, domain configuration shapes, non-resource modules, and the
  repository cache being unavailable.
  """

  use ExUnit.Case, async: true

  alias AshScylla.DataLayer.Resolution

  @domain AshScylla.ResolutionTestDomain

  defmodule PlainModule do
    @moduledoc false
  end

  describe "table_name/2" do
    test "the one-arity call defaults the domain" do
      resource = AshScylla.PagedResource

      assert Resolution.table_name(resource) == Resolution.table_name(resource, nil)

      assert Resolution.raw_table_name(resource) ==
               Resolution.raw_table_name(resource, nil)
    end
  end

  describe "domain_repo/1" do
    test "reads the repo from a map-configured domain" do
      Application.put_env(:ash_scylla, @domain, %{repo: AshScylla.TestRepo})
      on_exit(fn -> Application.delete_env(:ash_scylla, @domain) end)

      assert Resolution.domain_repo(@domain) == AshScylla.TestRepo
    end

    test "ignores an unexpected configuration shape" do
      Application.put_env(:ash_scylla, @domain, :bogus)
      on_exit(fn -> Application.delete_env(:ash_scylla, @domain) end)

      assert Resolution.domain_repo(@domain) == nil
    end

    test "a non-atom is not a domain" do
      assert Resolution.domain_repo("not-a-domain") == nil
    end
  end

  describe "domain_of/1" do
    test "a module that is not a resource has no domain and no repo" do
      assert_raise RuntimeError, ~r/No repo configured/, fn ->
        Resolution.repo(PlainModule)
      end
    end
  end
end
