defmodule Ixway.Pricing.UndeclaredPriceTest do
  @moduledoc """
  ADR-0300: what a local request with no token rate, and a subscription
  request, cost under each pricing policy, and that a declared price always
  wins. Settings live in a shared cache, so this module is not async.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Backend, Registry, RoutingDecision}
  alias Ixway.Observe.{Envelope, Settlement}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.{BilledMode, Table, UndeclaredPrice}

  @local "undeclared-local"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Table.refresh()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()

      for traffic <- [:local, :subscription],
          do: :ets.delete(SettingsCache.table(), UndeclaredPrice.key(traffic))
    end)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: @local,
          engine: :ollama,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["local-model"]
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()
    :ok
  end

  defp policy(traffic, value), do: {:ok, _} = Settings.put(UndeclaredPrice.key(traffic), value)

  defp model, do: "undeclared-#{System.unique_integer([:positive])}"

  # A standalone local request: dispatch recorded that the token policy
  # applies (`local_token_default`), as the gateway does for a local backend
  # with no hardware facts.
  defp local_request(model, usage \\ %{"input_tokens" => 1_000_000, "output_tokens" => 1_000_000}) do
    at = DateTime.utc_now()

    interval = %{
      backend_id: @local,
      resource_key: @local,
      cost_model: nil,
      local_token_default: true,
      ledger_basis_complete: true,
      upstream_started_at: DateTime.to_iso8601(at),
      completed_at: DateTime.to_iso8601(DateTime.add(at, 1_000, :millisecond))
    }

    %Envelope{
      ingress_dialect: :openai_chat,
      method: "POST",
      path: "/v1/chat/completions",
      requested_at: at,
      upstream_started_at: at,
      completed_at: DateTime.add(at, 1_000, :millisecond),
      status: :ok,
      http_status: 200,
      requested_model: model,
      resolved_model: model,
      backend_id: @local,
      request_body: ~s({"model":"#{model}","messages":[]}),
      response_body: "{}",
      egress_path: :req_llm,
      usage_override: usage,
      routing_decision: %RoutingDecision{
        feature_values: %{
          local_resource_usage: %{version: 1, complete: true, intervals: [interval]}
        }
      }
    }
  end

  defp rows(model, rates, extra \\ %{}) do
    {:ok, _} =
      Table.put_rows(
        for {meter, rate} <- rates do
          Map.merge(
            %{
              pattern: model,
              backend_id: @local,
              usage_type: meter,
              usd_per_million: rate,
              effective_from: ~U[2026-01-01 00:00:00Z],
              provenance: "override",
              source_ref: "undeclared-price-test"
            },
            extra
          )
        end
      )
  end

  defp catalogue(model, backend, rates),
    do: rows(model, rates, %{backend_id: backend, provenance: "catalog", source_ref: nil})

  defp fields(envelope), do: Settlement.prepare(envelope).fields

  describe "local tokens without a declared rate" do
    test "zero settles $0.00 by policy, a recorded choice rather than a missing price" do
      policy(:local, "zero")
      fields = fields(local_request(model()))

      refute fields.unpriced
      assert Decimal.equal?(fields.cost_usd, 0)
      assert fields.cost_provenance == "policy_zero"
      assert fields.cost_basis == "policy_zero"

      assert fields.cost_breakdown["undeclared_price"] == %{
               "traffic" => "local",
               "setting" => "pricing.local_tokens",
               "policy" => "zero"
             }
    end

    test "the default is zero, which keeps the $0 local tokens settled at before" do
      fields = fields(local_request(model()))
      assert fields.cost_basis == "policy_zero"
      assert Decimal.equal?(fields.cost_usd, 0)
    end

    test "unpriced leaves the cost unknown and names the missing local price" do
      policy(:local, "unpriced")
      fields = fields(local_request(model()))

      assert fields.unpriced
      assert fields.cost_usd == nil
      assert fields.cost_basis == "local_price_undeclared"
      assert fields.cost_breakdown["reason"] == "local_price_undeclared"
      assert fields.cost_breakdown["undeclared_price"]["policy"] == "unpriced"
    end

    test "api_equivalent estimates at the model's catalogue listing" do
      policy(:local, "api_equivalent")
      model = model()
      catalogue(model, nil, [{"input", "1"}, {"output", "2"}])
      Table.refresh()

      fields = fields(local_request(model))

      refute fields.unpriced
      assert Decimal.equal?(fields.cost_usd, 3)
      assert fields.cost_provenance == "estimated_api_equivalent"
      assert fields.cost_basis == "estimated_api_equivalent"
      assert length(fields.cost_row_ids) == 2
    end

    test "api_equivalent accepts provider listings that agree and refuses ones that do not" do
      policy(:local, "api_equivalent")
      agreed = model()
      catalogue(agreed, "provider-a", [{"input", "1"}, {"output", "2"}])
      catalogue(agreed, "provider-b", [{"input", "1.0"}, {"output", "2.00"}])
      disputed = model()
      catalogue(disputed, "provider-a", [{"input", "1"}, {"output", "2"}])
      catalogue(disputed, "provider-b", [{"input", "5"}, {"output", "2"}])
      Table.refresh()

      assert Decimal.equal?(fields(local_request(agreed)).cost_usd, 3)

      disputed = fields(local_request(disputed))
      assert disputed.unpriced
      assert disputed.cost_basis == "local_price_undeclared"
    end

    test "api_equivalent with no catalogue listing stays unpriced, never $0" do
      policy(:local, "api_equivalent")
      fields = fields(local_request(model()))

      assert fields.unpriced
      assert fields.cost_usd == nil
      assert fields.cost_basis == "local_price_undeclared"
      assert fields.cost_breakdown["reason"] == "no_api_equivalent"
    end

    test "a declared rate wins under every policy" do
      model = model()
      rows(model, [{"input", "2"}, {"output", "12"}])
      catalogue(model, nil, [{"input", "100"}, {"output", "100"}])
      Table.refresh()

      for value <- UndeclaredPrice.values() do
        policy(:local, value)
        fields = fields(local_request(model))

        refute fields.unpriced
        assert Decimal.equal?(fields.cost_usd, 14), "#{value}: #{inspect(fields.cost_usd)}"
        assert fields.cost_provenance == "override"
        assert fields.cost_basis == nil
      end
    end

    test "a declared $0 rate is a declared price, not the policy" do
      policy(:local, "unpriced")
      model = model()
      rows(model, [{"input", "0"}, {"output", "0"}])
      Table.refresh()

      fields = fields(local_request(model))
      refute fields.unpriced
      assert Decimal.equal?(fields.cost_usd, 0)
      assert fields.cost_provenance == "override"
    end

    test "a policy $0 beside declared rates keeps the declared total" do
      policy(:local, "zero")
      model = model()
      rows(model, [{"input", "2"}, {"output", "12"}])
      Table.refresh()

      usage = %{
        "input_tokens" => 1_000_000,
        "output_tokens" => 1_000_000,
        "cache_read_tokens" => 1_000_000,
        "input_includes_cached" => false
      }

      fields = fields(local_request(model, usage))
      assert Decimal.equal?(fields.cost_usd, 14)
      assert fields.cost_provenance == "mixed"
      assert fields.cost_basis == nil
    end
  end

  describe "subscription requests" do
    setup do
      id = "undeclared-anthropic-#{System.unique_integer([:positive])}"
      :ok = Registry.put_backend(%Backend{id: id, provider: :anthropic, subscription: %{}})
      on_exit(fn -> Registry.delete_backend(id) end)
      %{backend: id}
    end

    defp subscription_request(backend, usage) do
      at = DateTime.utc_now()

      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: at,
        completed_at: at,
        status: :ok,
        http_status: 200,
        requested_model: "claude-sonnet-5-5",
        resolved_model: "claude-sonnet-5-5",
        backend_id: backend,
        request_body: ~s({"model":"claude-sonnet-5-5","messages":[]}),
        response_body: "{}",
        egress_path: :passthrough,
        usage_override: usage,
        routing_decision: %RoutingDecision{
          feature_values: %{subscription_cost_basis: :subscription}
        }
      }
    end

    @usage %{
      "input_tokens" => 10_000,
      "output_tokens" => 1_000,
      "input_includes_cached" => false,
      "usage_complete" => true
    }

    test "unpriced, the default, keeps subscription_unallocated", %{backend: backend} do
      fields = fields(subscription_request(backend, @usage))
      assert fields.unpriced
      assert fields.cost_basis == "subscription_unallocated"
      assert fields.cost_breakdown == nil
    end

    test "zero settles $0.00 by policy and stays a subscription row", %{backend: backend} do
      policy(:subscription, "zero")
      fields = fields(subscription_request(backend, @usage))

      refute fields.unpriced
      assert Decimal.equal?(fields.cost_usd, 0)
      assert fields.cost_basis == "policy_zero"
      assert UndeclaredPrice.subscription?(fields)
    end

    test "api_equivalent records the API list-price estimate", %{backend: backend} do
      policy(:subscription, "api_equivalent")
      fields = fields(subscription_request(backend, @usage))

      refute fields.unpriced
      # The packaged catalogue's standard request: input $0.02 + output $0.01.
      assert Decimal.equal?(fields.cost_usd, Decimal.new("0.03"))
      assert fields.cost_basis == "estimated_api_equivalent"
      assert fields.cost_provenance == "estimated_api_equivalent"
      assert fields.cost_row_ids == []
      assert fields.cost_breakdown["undeclared_price"]["reference_provider"] == "anthropic"
      assert UndeclaredPrice.subscription?(fields)
    end

    test "api_equivalent without an estimate stays unallocated with the reason", %{
      backend: backend
    } do
      policy(:subscription, "api_equivalent")
      fields = fields(subscription_request(backend, Map.delete(@usage, "input_includes_cached")))

      assert fields.unpriced
      assert fields.cost_basis == "subscription_unallocated"
      assert fields.cost_breakdown["reason"] == "no_api_equivalent"
    end
  end

  describe "savings and key budgets under the pricing policy" do
    test "a policy outcome records its baseline but no saving" do
      refute UndeclaredPrice.counts_toward_savings?("policy_zero")
      refute UndeclaredPrice.counts_toward_savings?("estimated_api_equivalent")
      assert UndeclaredPrice.counts_toward_savings?(nil)
      assert UndeclaredPrice.counts_toward_savings?("subscription_unallocated")
    end

    test "an estimate counts toward key budgets and a policy $0 adds nothing" do
      assert Decimal.equal?(
               BilledMode.budget_usd(%{
                 cost_usd: Decimal.new("0.045"),
                 basis: "estimated_api_equivalent"
               }),
               Decimal.new("0.045")
             )

      assert Decimal.equal?(
               BilledMode.budget_usd(%{cost_usd: Decimal.new(0), cost_basis: "policy_zero"}),
               0
             )

      assert BilledMode.budget_usd(%{cost_usd: nil, basis: "local_price_undeclared"}) == nil
    end
  end
end
