defmodule Ixway.Pricing.CloudflareWorkersAITest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Registry
  alias Ixway.Pricing.{PriceRow, Seeder, Table}

  @model "@cf/openai/gpt-oss-20b"

  test "seeding scopes positive catalogue prices without inventing free allowance or missing rates" do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "workers-ai-pricing",
          provider: :cloudflare_workers_ai,
          base_url:
            "https://api.cloudflare.com/client/v4/accounts/0123456789abcdef0123456789abcdef/ai/v1",
          models: [@model, "@cf/example/unpriced"],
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
    assert {:ok, %{inserted: count}} = Seeder.run(now: now)
    assert count >= 2
    rows = Repo.all(from r in PriceRow, where: r.backend_id == "workers-ai-pricing")
    assert Enum.all?(rows, &(&1.pattern == @model and &1.provenance == "catalog"))
    assert Enum.all?(rows, &String.starts_with?(&1.source_ref, "llm_db "))

    for meter <- ["input", "output"] do
      assert {:ok, row} = Table.resolve(@model, meter, now, "workers-ai-pricing")
      assert Decimal.positive?(row.usd_per_million)
    end

    assert :unpriced = Table.resolve(@model, "input", now, "other-cloudflare-account")
    assert :unpriced = Table.resolve("@cf/example/unpriced", "input", now, "workers-ai-pricing")
  end
end
