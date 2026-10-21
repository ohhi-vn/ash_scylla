defmodule TmpProbeTest do
  use ExUnit.Case, async: false

  test "probe" do
    IO.puts(
      "PROBE multitenancy: #{inspect(AshScylla.DataLayer.Dsl.multitenancy(AshScylla.KeyspaceTenantResource))}"
    )

    IO.puts(
      "PROBE effective: #{inspect(AshScylla.DataLayer.effective_multitenancy_strategy(AshScylla.KeyspaceTenantResource))}"
    )

    IO.puts(
      "PROBE table: #{inspect(AshScylla.DataLayer.qualified_table(AshScylla.KeyspaceTenantResource, nil, "org_one"))}"
    )
  end
end
