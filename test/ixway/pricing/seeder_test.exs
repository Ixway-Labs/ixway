defmodule Ixway.Pricing.SeederTest do
  # Seeding refreshes the global Pricing.Table ETS snapshot, so the module
  # cannot be async.
  use Ixway.DataCase, async: false

  alias Ixway.Pricing.PriceRow
  alias Ixway.Pricing.Seeder
  alias Ixway.Pricing.Table

  @t1 ~U[2026-03-01 00:00:00Z]
  @t2 ~U[2026-03-02 00:00:00Z]
  @t3 ~U[2026-03-03 00:00:00Z]

  describe "model_rows/1 mapping" do
    test "legacy cost retains explicit rates without inventing TTLs" do
      model = %{
        id: "seeder-fake-full",
        cost: %{input: 4.0, output: 20.0, cache_read: 0.5, cache_write: 5.0}
      }

      rows = by_usage_type(Seeder.model_rows(model))
      assert map_size(rows) == 4
      assert_rate(rows["input"], "4.0")
      assert_rate(rows["output"], "20.0")
      assert_rate(rows["cache_read"], "0.5")
      assert_rate(rows["cache_write"], "5.0")
      refute Map.has_key?(rows, "cache_write_5m")
      refute Map.has_key?(rows, "cache_write_1h")
    end

    test "explicit components normalize per-million without filling from legacy cost" do
      model = %{
        id: "seeder-fake-comp",
        cost: %{input: 99.0, output: 99.0, cache_read: 99.0},
        pricing: %{
          currency: "USD",
          components: [
            %{id: "token.input", kind: "token", unit: "token", per: 1000, rate: 0.002},
            %{id: "token.output", kind: "token", unit: "token", per: 1_000_000, rate: 10.0}
          ]
        }
      }

      rows = by_usage_type(Seeder.model_rows(model))
      assert_rate(rows["input"], "2.0")
      assert_rate(rows["output"], "10.0")
      assert map_size(rows) == 2
    end

    test "fees and absent pricing yield no flat rows" do
      assert Seeder.model_rows(%{id: "seeder-fake-none", cost: nil, pricing: nil}) == []

      assert Seeder.model_rows(%{
               id: "fees",
               cost: %{input: 1},
               pricing: %{
                 currency: "USD",
                 components: [
                   %{id: "tool.web_search", kind: "tool", rate: 10.0, per: 1000}
                 ]
               }
             }) == []
    end
  end

  describe "the standard-request projection (ADR-0277)" do
    @claude_like %{
      id: "seeder-claude-like",
      pricing: %{
        currency: "USD",
        components: [
          %{
            id: "tool.web_search",
            kind: "tool",
            unit: "call",
            rate: 10.0,
            per: 1000,
            tool: "web_search"
          },
          %{id: "token.input", kind: "token", unit: "token", rate: 3.0, per: 1_000_000},
          %{id: "token.output", kind: "token", unit: "token", rate: 15.0, per: 1_000_000},
          %{
            id: "token.cache_write",
            kind: "token",
            unit: "token",
            meter: "cache_write_tokens",
            rate: 3.75,
            per: 1_000_000,
            applies_when: %{"cache_ttl" => "5m"}
          },
          %{
            id: "token.cache_write.1h",
            kind: "token",
            unit: "token",
            meter: "cache_write_tokens",
            derives_from: "token.input",
            multiplier: 2.0,
            per: 1_000_000,
            applies_when: %{"cache_ttl" => "1h"}
          },
          %{
            id: "pricing.batch",
            kind: "other",
            unit: "other",
            applies_to: ["token.*"],
            applies_when: %{"api" => "batch"},
            multiplier: 0.5
          }
        ]
      }
    }

    test "the one-hour write is the stated derivation and says so; web search is per call" do
      rows = by_usage_type(Seeder.model_rows(@claude_like))

      assert Map.keys(rows) |> Enum.sort() ==
               ~w(cache_write_1h cache_write_5m input output web_search)

      assert_rate(rows["cache_write_1h"], "6.0")
      assert rows["cache_write_1h"].source_ref =~ "derived"
      refute rows["input"].source_ref =~ "derived"
      assert_rate(rows["web_search"], "10000")
    end

    test "a dry run names what each loaded model carries and what it set aside" do
      assert {:ok, summary} =
               Seeder.run(models: [{"route-a", @claude_like}], now: @t1, dry_run: true)

      assert summary.inserted == 5
      assert summary.skipped == []

      assert [
               %{
                 backend: "route-a",
                 model: "seeder-claude-like",
                 fees_metered: ["web_search"],
                 fees_unmetered: [],
                 conditions: ["api:batch"]
               }
             ] = summary.loaded_with

      refute Repo.exists?(PriceRow)
    end

    test "a passthrough backend that declares its provider gets scoped Claude rows" do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "anthropic-passthrough",
            provider: :anthropic,
            dialect: :anthropic,
            base_url: "https://api.anthropic.com",
            auth: :client_passthrough,
            models: ["claude-sonnet-5-5"]
          }
        ],
        aliases: [],
        baseline: nil
      )

      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Ixway.Gateway.Registry.reload()
      end)

      assert {:ok, summary} = Seeder.run(now: @t1)
      assert summary.inserted == 6

      assert [%{model: "claude-sonnet-5-5", backend: "anthropic-passthrough"}] =
               summary.loaded_with

      assert {:ok, %{usd_per_million: search}} =
               Table.resolve("claude-sonnet-5-5", "web_search", @t1, "anthropic-passthrough")

      assert Decimal.eq?(search, 10_000)

      assert {:ok, %{usd_per_million: one_hour}} =
               Table.resolve("claude-sonnet-5-5", "cache_write_1h", @t1, "anthropic-passthrough")

      assert Decimal.eq?(one_hour, 4)
    end
  end

  describe "run/1 effective-dating mechanics (via the :rows seam)" do
    test "insert, then unchanged, then close+insert when the rate changes" do
      rows_v1 = [seam_row("seeder-seam-model", "input", "3.00")]

      assert {:ok, %{inserted: 1, closed: 0, unchanged: 0}} =
               Seeder.run(rows: rows_v1, now: @t1)

      assert {:ok, %{inserted: 0, closed: 0, unchanged: 1}} =
               Seeder.run(rows: rows_v1, now: @t2)

      rows_v2 = [seam_row("seeder-seam-model", "input", "3.50")]

      assert {:ok, %{inserted: 1, closed: 1, unchanged: 0}} =
               Seeder.run(rows: rows_v2, now: @t3)

      assert [old_row, new_row] =
               Repo.all(
                 from r in PriceRow,
                   where: r.pattern == "seeder-seam-model",
                   order_by: [asc: r.effective_from]
               )

      # The superseded row is closed, never mutated or deleted.
      assert old_row.effective_from == @t1
      assert old_row.effective_to == @t3
      assert_rate(%{usd_per_million: old_row.usd_per_million}, "3.00")

      assert new_row.effective_from == @t3
      assert new_row.effective_to == nil
      assert_rate(%{usd_per_million: new_row.usd_per_million}, "3.50")

      assert Enum.all?([old_row, new_row], &(&1.provenance == "catalog"))
      assert Enum.all?([old_row, new_row], &is_nil(&1.backend_id))

      # History remains resolvable: the old rate at @t2, the new rate at @t3.
      assert {:ok, historical} = Table.resolve("seeder-seam-model", "input", @t2, nil)
      assert Decimal.compare(historical.usd_per_million, Decimal.new("3.00")) == :eq

      assert {:ok, current} = Table.resolve("seeder-seam-model", "input", @t3, nil)
      assert Decimal.compare(current.usd_per_million, Decimal.new("3.50")) == :eq
    end

    test "the same rate at a different decimal scale is unchanged, not a new row" do
      assert {:ok, %{inserted: 1}} =
               Seeder.run(rows: [seam_row("seeder-scale-model", "input", "2.50")], now: @t1)

      assert {:ok, %{inserted: 0, closed: 0, unchanged: 1}} =
               Seeder.run(rows: [seam_row("seeder-scale-model", "input", "2.5")], now: @t2)
    end

    test "an invalid desired row is rejected before anything is written" do
      bad = [seam_row("seeder-invalid-model", "not_a_usage_type", "1.00")]

      assert {:error, %Ecto.Changeset{valid?: false}} = Seeder.run(rows: bad, now: @t1)
      refute Repo.exists?(from r in PriceRow, where: r.pattern == "seeder-invalid-model")
    end
  end

  describe "run/1 against the llm_db catalog" do
    test "the default path seeds only configured models and scopes their rates to the backend" do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "groq-primary",
            provider: :groq,
            auth: :provider,
            models: ["qwen/qwen3.8-27b"]
          }
        ],
        aliases: [],
        baseline: nil
      )

      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Ixway.Gateway.Registry.reload()
      end)

      assert {:ok, %{inserted: 2, closed: 0, unchanged: 0}} = Seeder.run(now: @t1)

      rows = Repo.all(from r in PriceRow, order_by: [asc: r.usage_type])
      assert Enum.all?(rows, &(&1.pattern == "qwen/qwen3.8-27b"))
      assert Enum.all?(rows, &(&1.backend_id == "groq-primary"))

      assert {:ok, _rate} =
               Table.resolve("qwen/qwen3.8-27b", "input", @t1, "groq-primary")

      assert :unpriced = Table.resolve("qwen/qwen3.8-27b", "input", @t1, "some-other-backend")
    end

    test "reseeding is a no-op and a tampered rate is closed and replaced" do
      assert {:ok, first} = Seeder.run(providers: [:groq], now: @t1)
      assert first.inserted > 0
      assert first.closed == 0 and first.unchanged == 0

      assert {:ok, second} = Seeder.run(providers: [:groq], now: @t2)
      assert second.inserted == 0 and second.closed == 0 and second.unchanged == first.inserted
      assert second.skipped == first.skipped

      victim =
        Repo.one!(
          from r in PriceRow,
            where: is_nil(r.effective_to),
            order_by: [asc: r.pattern, asc: r.usage_type],
            limit: 1
        )

      Repo.update_all(
        from(r in PriceRow, where: r.id == ^victim.id),
        set: [usd_per_million: Decimal.add(victim.usd_per_million, 1)]
      )

      assert {:ok, third} = Seeder.run(providers: [:groq], now: @t3)
      assert third.inserted == 1 and third.closed == 1 and third.unchanged == first.inserted - 1

      # The tampered row was closed at @t3, and the replacement restores the
      # catalog rate from @t3 onward.
      closed = Repo.get!(PriceRow, victim.id)
      assert closed.effective_to == @t3

      replacement =
        Repo.one!(
          from r in PriceRow,
            where:
              r.pattern == ^victim.pattern and r.usage_type == ^victim.usage_type and
                is_nil(r.effective_to)
        )

      assert replacement.effective_from == @t3
      assert Decimal.compare(replacement.usd_per_million, victim.usd_per_million) == :eq
    end

    test "bulk catalog rows stay unscoped without invented one-hour tiers" do
      assert {:ok, %{inserted: inserted}} = Seeder.run(providers: [:groq], now: @t1)
      assert inserted > 0

      refute Repo.exists?(
               from r in PriceRow, where: r.provenance != "catalog" or not is_nil(r.backend_id)
             )

      refute Repo.exists?(from r in PriceRow, where: r.usage_type == "cache_write_1h")
    end
  end

  defp seam_row(pattern, usage_type, rate) do
    %{
      pattern: pattern,
      usage_type: usage_type,
      usd_per_million: Decimal.new(rate),
      source_ref: "seam test"
    }
  end

  defp by_usage_type(rows), do: Map.new(rows, &{&1.usage_type, &1})

  defp assert_rate(%{usd_per_million: %Decimal{} = actual}, expected) do
    assert Decimal.compare(actual, Decimal.new(expected)) == :eq,
           "expected rate #{expected}, got #{actual}"
  end
end
