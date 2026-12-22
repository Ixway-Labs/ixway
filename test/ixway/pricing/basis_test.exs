defmodule Ixway.Pricing.BasisTest do
  # One choice of how a request is priced, read by settlement and by the Route
  # inspector. For each basis: what the choice says, and that settling the
  # same request records exactly that basis. The settlement half held before
  # the choice was extracted, so the extraction changed nothing settlement
  # computes.
  use Ixway.DataCase, async: false

  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.{Registry, RoutingDecision, Utilization}
  alias Ixway.Observe.{Envelope, Settlement}
  alias Ixway.Pricing.{Basis, Table}

  @hardware %{
    idle_watts: 10,
    peak_watts: 100,
    usd_per_kwh: 0.20,
    capital_usd: 2_000,
    amortization_months: 36
  }

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "basis-cloud",
          engine: :cloud,
          dialect: :openai_chat,
          base_url: "https://cloud.example",
          auth: :none,
          models: ["basis-model"]
        },
        %{
          id: "basis-ollama",
          engine: :ollama,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["basis-model"]
        },
        %{
          id: "basis-gpu",
          engine: :ollama,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11435",
          auth: :none,
          models: ["basis-model"],
          cost_model: @hardware,
          max_parallel: 1
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()
    Utilization.put_window("basis-gpu", 600_000, 300_000)

    {:ok, 2} =
      Table.put_rows(
        for {usage_type, rate} <- [{"input", "2"}, {"output", "12"}] do
          %{
            pattern: "basis-model",
            usage_type: usage_type,
            usd_per_million: rate,
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "override",
            source_ref: "basis-test",
            backend_id: "basis-cloud"
          }
        end
      )

    Table.refresh()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Utilization.reset()
    end)

    :ok
  end

  defp envelope(backend, features \\ nil, egress \\ :req_llm) do
    first = DateTime.utc_now()

    %Envelope{
      ingress_dialect: :openai_chat,
      method: "POST",
      path: "/v1/chat/completions",
      requested_at: first,
      upstream_started_at: first,
      completed_at: DateTime.add(first, 1_000, :millisecond),
      status: :ok,
      http_status: 200,
      requested_model: "basis-model",
      resolved_model: "basis-model",
      backend_id: backend,
      request_body: ~s({"model":"basis-model","messages":[]}),
      response_body: "{}",
      egress_path: egress,
      routing_decision: features && %RoutingDecision{feature_values: features},
      usage_override: %{"input_tokens" => 2, "output_tokens" => 3, "usage_complete" => true}
    }
  end

  defp tariff do
    {:ok, tariff} =
      Tariff.normalize(%{
        "currency" => "USD",
        "source" => "basis-tariff",
        "coverage" => "request",
        "effective_from" => "2026-01-01T00:00:00Z",
        "components" =>
          for {meter, rate} <- [{"input", "2"}, {"output", "12"}] do
            %{
              "id" => meter,
              "meter" => meter,
              "rate" => rate,
              "per" => 1_000_000,
              "when" => %{},
              "charge_scope" => "full_request"
            }
          end
      })

    tariff
  end

  defp economics(tariffs), do: %{economics: %{"terms" => %{}, "tariffs" => tariffs}}

  defp cloud_key, do: Tariffs.key(%{backend: "basis-cloud", model: "basis-model"})

  defp evidence(envelope) do
    %{
      local_resource_usage: %{
        version: 1,
        complete: true,
        intervals: [
          %{
            backend_id: envelope.backend_id,
            resource_key: envelope.backend_id,
            cost_model: @hardware,
            ledger_basis_complete: true,
            upstream_started_at: DateTime.to_iso8601(envelope.upstream_started_at),
            completed_at: DateTime.to_iso8601(envelope.completed_at)
          }
        ]
      }
    }
  end

  # {name, envelope, the choice's tag, what settlement records}
  defp cases do
    gpu = envelope("basis-gpu")

    [
      {"price table", envelope("basis-cloud"), :price_table,
       %{cost_provenance: "override", unpriced: false}},
      {"subscription", envelope("basis-cloud", %{subscription_cost_basis: :subscription}),
       :subscription, %{cost_basis: "subscription_unallocated", unpriced: true}},
      {"codex subscription", envelope("basis-cloud", %{codex_cost_basis: :subscription}),
       :subscription, %{cost_basis: "subscription_unallocated", unpriced: true}},
      {"route tariff", envelope("basis-cloud", economics(%{cloud_key() => tariff()})),
       :route_tariff, %{cost_basis: "conditional_tariff", unpriced: false}},
      {"route tariff missing", envelope("basis-cloud", economics(%{})), :route_tariff,
       %{cost_basis: "tariff_missing", unpriced: true}},
      {"Ollama under captured economics", envelope("basis-ollama", economics(%{})), :price_table,
       %{cost_basis: nil, unpriced: true}},
      {"Ollama by name", envelope("basis-ollama"), :price_table,
       %{cost_basis: nil, unpriced: true}},
      {"hardware", gpu, :hardware, %{cost_basis: "amortized_observed", unpriced: false}},
      {"hardware under captured economics", envelope("basis-gpu", economics(%{})), :hardware,
       %{cost_basis: "amortized_observed", unpriced: false}},
      {"recorded resource evidence",
       %{gpu | routing_decision: %RoutingDecision{feature_values: evidence(gpu)}},
       :resource_evidence, %{cost_basis: "amortized_observed", unpriced: false}},
      {"native batch",
       envelope("basis-cloud", %{native_batch: %{"price_multiplier" => 0.5}}, :native_batch),
       :native_batch, %{cost_basis: "native_batch_declared_multiplier", unpriced: false}},
      {"judge",
       envelope(
         "basis-cloud",
         %{system_one: %{"rates" => %{"input" => "1", "output" => "1", "source" => "t"}}},
         :system_one
       ), :judgment, %{cost_basis: "system_one_declared", unpriced: false}}
    ]
  end

  test "each basis is chosen once, and settlement records the basis chosen" do
    for {name, envelope, tag, recorded} <- cases() do
      assert envelope |> Basis.choose() |> Basis.tag() == tag, name

      fields = Settlement.prepare(envelope).fields

      for {field, expected} <- recorded do
        assert Map.fetch!(fields, field) == expected, "#{name}: #{field}"
      end
    end
  end

  test "a route reached through a profile with a tariff on another model is a missing tariff" do
    # Economics are captured once any candidate has a tariff, so this route's
    # own request settles unpriced: tariff_missing (ADR-0124).
    other = Tariffs.key(%{backend: "basis-cloud", model: "other-model"})
    envelope = envelope("basis-cloud", economics(%{other => tariff(), cloud_key() => nil}))

    assert {:route_tariff, _economics} = Basis.choose(envelope)
    assert Settlement.prepare(envelope).fields.cost_basis == "tariff_missing"
  end
end
