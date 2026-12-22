defmodule Ixway.Pricing.LiveCompactionFixtureTest do
  use Ixway.DataCase, async: false

  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Observe.{Envelope, Settlement}
  alias Ixway.Pricing.{PriceRow, Table}

  @directory Path.expand("../../fixtures/pricing/anthropic-compaction-20261115", __DIR__)
  @meters ~w(input output cache_read cache_write_5m cache_write_1h)

  setup do
    metadata = @directory |> Path.join("metadata.json") |> File.read!() |> Jason.decode!()
    model = metadata["model"]
    Repo.delete_all(from p in PriceRow, where: p.pattern == ^model)

    for meter <- @meters do
      Repo.insert!(%PriceRow{
        pattern: model,
        usage_type: meter,
        usd_per_million: Decimal.new(metadata["pricing"][meter]),
        effective_from: ~U[2026-11-15 00:00:00Z],
        provenance: "catalog"
      })
    end

    Table.refresh()
    on_exit(fn -> Table.refresh() end)
    {:ok, metadata: metadata}
  end

  test "real unary and SSE compaction usage retains charges even with zero top-level tokens", %{
    metadata: metadata
  } do
    for capture <- metadata["captures"] do
      result = settle(metadata, capture)

      assert result.usage["input_tokens"] == 0
      assert result.usage["output_tokens"] == 0

      assert [%{"iteration_type" => "compaction", "input_tokens" => 99}] =
               result.usage["billing_iterations"]

      refute result.fields.unpriced
      assert Decimal.equal?(result.fields.cost_usd, capture["api_equivalent_usd"])
      assert Decimal.compare(result.fields.cost_usd, 0) == :gt

      assert Enum.all?(result.fields.cost_line_items, fn line ->
               line["iteration_index"] == 0 and line["iteration_type"] == "compaction"
             end)

      cache_meter = if capture["stream"], do: "cache_read", else: "cache_write_5m"
      cache = Enum.find(result.fields.cost_line_items, &(&1["usage_type"] == cache_meter))
      assert cache["tokens"] == 52_992
    end
  end

  test "custom tariffs refuse incomplete sampling totals on the real provider captures", %{
    metadata: metadata
  } do
    {:ok, tariff} =
      Tariff.normalize(%{
        "currency" => "USD",
        "source" => metadata["pricing"]["source"],
        "effective_from" => "2026-11-15T00:00:00Z",
        "coverage" => "request",
        "components" =>
          for meter <- @meters do
            %{
              "id" => meter,
              "meter" => meter,
              "rate" => metadata["pricing"][meter],
              "per" => 1_000_000,
              "when" => %{},
              "charge_scope" => "full_request"
            }
          end
      })

    key = Tariffs.key(%{backend: "compaction-live-fixture", model: metadata["model"]})

    decision = %RoutingDecision{
      feature_values: %{
        economics: %{"tariffs" => %{key => tariff}, "terms" => %{"request_coverage" => true}}
      }
    }

    for capture <- metadata["captures"] do
      result = settle(metadata, capture, decision)
      assert result.fields.unpriced
      assert result.fields.cost_usd == nil
      assert result.fields.cost_breakdown["reason"] == "sampling_iteration_tariff_unqualified"
    end
  end

  defp settle(metadata, capture, decision \\ nil) do
    body = File.read!(Path.join(@directory, capture["file"]))
    body = if capture["stream"], do: Jason.decode!(body), else: body
    assert Base.encode16(:crypto.hash(:sha256, body), case: :lower) == capture["fixture_sha256"]
    {:ok, at, 0} = DateTime.from_iso8601(capture["captured_at"])

    Settlement.prepare(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      status: :ok,
      http_status: 200,
      stream: capture["stream"],
      requested_model: metadata["model"],
      resolved_model: metadata["model"],
      backend_id: "compaction-live-fixture",
      routing_decision: decision,
      request_body: Jason.encode!(%{model: metadata["model"], messages: []}),
      response_body: body
    })
  end
end
