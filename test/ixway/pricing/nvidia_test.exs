defmodule Ixway.Pricing.NvidiaTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Registry
  alias Ixway.Pricing.{PriceRow, Seeder, Table}

  @model "nvidia/llama-3.1-nemotron-70b-instruct"

  test "normal seeding scopes exact NVIDIA catalogue rates without a free-tier fallback" do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "nvidia-pricing-contract",
          provider: :nvidia,
          models: [@model, "example/unpriced-chat"],
          auth: :none
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    now = DateTime.utc_now(:second)
    assert {:ok, %{inserted: 2}} = Seeder.run(now: now)
    rows = Repo.all(from r in PriceRow, where: r.backend_id == "nvidia-pricing-contract")
    assert Enum.sort(Enum.map(rows, & &1.usage_type)) == ["input", "output"]
    assert Enum.all?(rows, &(&1.pattern == @model and &1.provenance == "catalog"))
    assert Enum.all?(rows, &String.starts_with?(&1.source_ref, "llm_db "))
    assert Enum.all?(rows, &Decimal.equal?(&1.usd_per_million, 0))

    assert {:ok, row} = Table.resolve(@model, "input", now, "nvidia-pricing-contract")
    assert row.provenance == "catalog"
    assert :unpriced = Table.resolve(@model, "input", now, "another-provider")
    assert :unpriced = Table.resolve(@model, "cache_read", now, "nvidia-pricing-contract")

    assert :unpriced =
             Table.resolve("example/unpriced-chat", "input", now, "nvidia-pricing-contract")
  end
end
