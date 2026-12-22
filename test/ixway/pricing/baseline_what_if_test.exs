defmodule Ixway.Pricing.BaselineWhatIfTest do
  # The Baseline tab's what-if: recorded usage re-priced at a baseline,
  # never written back.
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Pricing.{BaselineWhatIf, Table}

  defp settle(model) do
    {:ok, key, _} = Keys.create_key(%{name: "wi-#{System.unique_integer([:positive])}"})
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Observe.emit(%Envelope{
      key: key,
      ingress_dialect: :anthropic,
      egress_path: :passthrough,
      method: "POST",
      path: "/v1/messages",
      requested_at: now,
      completed_at: DateTime.add(now, 1, :second),
      request_ids: %{ours: id},
      requested_model: model,
      resolved_model: model,
      backend_id: "wi-cloud",
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: Ecto.UUID.generate(), source: "client_header"},
      request_body: ~s({"model":"#{model}","messages":[]}),
      usage_override: %{
        "input_tokens" => 1_000_000,
        "output_tokens" => 0,
        "input_includes_cached" => false,
        "usage_complete" => true
      }
    })

    Observe.sync()
  end

  setup do
    {:ok, _} =
      Table.put_rows([
        %{
          pattern: "wi-actual",
          usage_type: "input",
          usd_per_million: "2",
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: "wi-actual",
          usage_type: "output",
          usd_per_million: "2",
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    {:ok, _} =
      Table.put_rows(
        for {meter, rate} <- [{"input", "10"}, {"output", "10"}] do
          %{
            pattern: "wi-baseline",
            usage_type: meter,
            usd_per_million: rate,
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "catalog",
            backend_id: "wi-provider"
          }
        end
      )

    Table.refresh()
    :ok
  end

  test "re-prices recorded usage at each baseline, and needs both sides for a saving" do
    settle("wi-actual")
    settle("wi-unpriced")

    since = DateTime.add(DateTime.utc_now(), -3600)

    {[at_provider, model_only, none], false} =
      BaselineWhatIf.compare(
        [
          %{model: "wi-baseline", backend: "wi-provider"},
          %{model: "wi-baseline", backend: nil},
          nil
        ],
        since
      )

    assert at_provider.requests == 2
    assert Decimal.equal?(at_provider.baseline_cost, "20")
    assert Decimal.equal?(at_provider.saving, "8")
    assert at_provider.with_saving == 1

    # A model-only baseline reads no provider-scoped rate.
    assert model_only.baseline_unpriced == 2
    assert model_only.saving == nil
    assert none == nil
  end
end
