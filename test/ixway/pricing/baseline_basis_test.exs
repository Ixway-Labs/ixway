defmodule Ixway.Pricing.BaselineBasisTest do
  # ADR-0270: a request's saving is measured against the model it asked for,
  # with the declared baseline as the fallback or, when chosen, the override.
  # Reloads the registry and reads the global price snapshot, so not async.
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Baseline, Registry, RoutingDecision}
  alias Ixway.Observe.{Envelope, Settlement}
  alias Ixway.Pricing.{BaselineBasis, Table}

  @from ~U[2026-01-01 00:00:00Z]
  @at ~U[2026-06-01 00:00:00Z]
  @usage %{"input_tokens" => 1000, "output_tokens" => 1000}

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "bb-cloud",
          engine: :cloud,
          provider: :anthropic,
          dialect: :anthropic,
          base_url: "https://cloud.example",
          auth: :none,
          models: ["bb-sonnet", "bb-opus", "bb-gpt"]
        },
        %{
          id: "bb-local",
          engine: :ollama,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["bb-qwen", "bb-glm", "bb-gpt"]
        }
      ],
      aliases: [%{name: "bb-fast", targets: [%{backend: "bb-cloud", model: "bb-sonnet"}]}],
      intents: [
        %{
          name: "ixway/bb-auto",
          capability: :frontier,
          targets: [%{backend: "bb-local", model: "bb-qwen"}]
        }
      ],
      baseline: nil
    )

    Registry.reload()

    {:ok, _} =
      Table.put_rows([
        row("bb-sonnet", "input", "3", "bb-cloud"),
        row("bb-sonnet", "output", "15", "bb-cloud"),
        row("bb-opus", "input", "15", "bb-cloud"),
        row("bb-opus", "output", "75", "bb-cloud"),
        row("bb-qwen", "input", "0.1", "bb-local"),
        row("bb-qwen", "output", "0.1", "bb-local"),
        row("bb-gpt", "input", "2", "bb-cloud"),
        row("bb-gpt", "output", "8", "bb-cloud"),
        row("bb-gpt", "input", "1", "bb-local"),
        row("bb-gpt", "output", "4", "bb-local"),
        row("bb-unscoped", "input", "1", nil),
        row("bb-unscoped", "output", "2", nil)
      ])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  defp row(model, usage_type, rate, backend) do
    %{
      pattern: model,
      usage_type: usage_type,
      usd_per_million: Decimal.new(rate),
      effective_from: @from,
      provenance: "catalog",
      backend_id: backend
    }
  end

  defp declared(basis \\ :requested) do
    Baseline.from_config!(%{
      model: "bb-sonnet",
      backend: "bb-cloud",
      ref: "MSA-1",
      effective_from: @from,
      basis: basis
    })
  end

  defp request(
         requested,
         resolved,
         backend,
         decision \\ %RoutingDecision{resolved_via: :explicit}
       ) do
    %{
      requested_model: requested,
      resolved_model: resolved,
      backend_id: backend,
      requested_at: @at,
      routing_decision: decision
    }
  end

  defp usd(text), do: Decimal.new(text)

  describe "requested mode, the default" do
    test "prices the requested model where it would otherwise have gone" do
      result =
        BaselineBasis.compute(
          request("bb-opus", "bb-qwen", "bb-local"),
          @usage,
          usd("0.0002"),
          declared()
        )

      assert result.baseline_model == "bb-opus"
      # 1000 × 15/1M + 1000 × 75/1M
      assert Decimal.equal?(result.baseline_cost_usd, usd("0.09"))
      assert Decimal.equal?(result.saving_usd, usd("0.0898"))
      assert result.methodology_version == 4
      assert result.inputs["baseline_basis"] == "requested"
      assert result.inputs["requested_model"] == "bb-opus"
      assert result.inputs["baseline_backend"] == "bb-cloud"
      assert result.inputs["baseline_ref"] == nil
    end

    test "a declaration's mode defaults to requested" do
      assert BaselineBasis.mode(declared()) == :requested
      assert BaselineBasis.mode(nil) == :requested
      assert BaselineBasis.mode(declared(:declared)) == :declared
    end

    test "a request served by exactly the model it asked for saves nothing" do
      actual = Ixway.Pricing.cost("bb-opus", @usage, @at, "bb-cloud").cost_usd

      result =
        BaselineBasis.compute(
          request("bb-opus", "bb-opus", "bb-cloud"),
          @usage,
          actual,
          declared()
        )

      assert result.baseline_model == "bb-opus"
      assert Decimal.equal?(result.saving_usd, 0)
      assert result.inputs["baseline_basis"] == "requested"
    end

    test "the serving backend's price for the requested model comes first" do
      result =
        BaselineBasis.compute(request("bb-gpt", "bb-qwen", "bb-local"), @usage, nil, declared())

      assert result.inputs["baseline_backend"] == "bb-local"
      assert Decimal.equal?(result.baseline_cost_usd, usd("0.005"))
    end

    test "a price scoped to no provider is the last scope" do
      result =
        BaselineBasis.compute(request("bb-unscoped", "bb-qwen", "bb-local"), @usage, nil, nil)

      assert result.inputs["baseline_basis"] == "requested"
      assert result.inputs["baseline_backend"] == nil
      assert Decimal.equal?(result.baseline_cost_usd, usd("0.003"))
    end

    test "a routing profile named no model, so the declared baseline stands in" do
      decision = %RoutingDecision{resolved_via: :intent, intent: "ixway/bb-auto"}

      result =
        BaselineBasis.compute(
          request("ixway/bb-auto", "bb-qwen", "bb-local", decision),
          @usage,
          usd("0.0002"),
          declared()
        )

      assert result.baseline_model == "bb-sonnet"
      assert Decimal.equal?(result.baseline_cost_usd, usd("0.018"))
      assert result.methodology_version == 4
      assert result.inputs["baseline_basis"] == "declared_fallback"
      assert result.inputs["fallback_reason"] == "routing_profile"
      assert result.inputs["requested_model"] == "ixway/bb-auto"
      assert result.inputs["baseline_ref"] == "MSA-1"
    end

    test "a plain model a default profile routed is still the requested model" do
      decision = %RoutingDecision{resolved_via: :key_default_intent, intent: "ixway/bb-auto"}

      result =
        BaselineBasis.compute(
          request("bb-opus", "bb-qwen", "bb-local", decision),
          @usage,
          nil,
          declared()
        )

      assert result.baseline_model == "bb-opus"
      assert result.inputs["baseline_basis"] == "requested"
    end

    test "an alias named no model, so the declared baseline stands in" do
      decision = %RoutingDecision{resolved_via: :alias}

      result =
        BaselineBasis.compute(
          request("bb-fast", "bb-sonnet", "bb-cloud", decision),
          @usage,
          nil,
          declared()
        )

      assert result.inputs["baseline_basis"] == "declared_fallback"
      assert result.inputs["fallback_reason"] == "alias"
    end

    test "without a recorded decision, the registry's names are the backstop" do
      result =
        BaselineBasis.compute(
          request("bb-fast", "bb-sonnet", "bb-cloud", nil),
          @usage,
          nil,
          declared()
        )

      assert result.inputs["fallback_reason"] == "alias"
    end

    test "a rerouted request for a model with no price falls back to the declared baseline" do
      result =
        BaselineBasis.compute(
          request("bb-mystery", "bb-qwen", "bb-local"),
          @usage,
          nil,
          declared()
        )

      assert result.baseline_model == "bb-sonnet"
      assert result.inputs["baseline_basis"] == "declared_fallback"
      assert result.inputs["fallback_reason"] == "unpriced_model"
    end

    test "with no declared baseline, an unpriceable request's baseline is unpriced, never $0" do
      decision = %RoutingDecision{resolved_via: :intent, intent: "ixway/bb-auto"}

      result =
        BaselineBasis.compute(
          request("ixway/bb-auto", "bb-qwen", "bb-local", decision),
          @usage,
          usd("0.0002"),
          nil
        )

      assert result.unpriced
      assert result.baseline_cost_usd == nil
      assert result.saving_usd == nil
      assert result.methodology_version == 4
      assert result.inputs["baseline_basis"] == "requested"
      assert result.inputs["unpriced_reason"] == "routing_profile"
    end

    test "a model served as asked with no price is unpriced, not measured against the fallback" do
      result =
        BaselineBasis.compute(request("bb-glm", "bb-glm", "bb-local"), @usage, nil, declared())

      assert result.baseline_model == "bb-glm"
      assert result.unpriced
      assert result.inputs["baseline_basis"] == "requested"
      assert result.inputs["unpriced_reason"] == "served_as_requested"
    end

    test "no model named and no declaration records no counterfactual" do
      assert BaselineBasis.compute(request(nil, nil, nil, nil), @usage, nil, nil) == nil
    end
  end

  describe "declared mode, the override" do
    test "ignores the requested model and keeps methodology version 3" do
      result =
        BaselineBasis.compute(
          request("bb-opus", "bb-qwen", "bb-local"),
          @usage,
          usd("0.0002"),
          declared(:declared)
        )

      assert result.baseline_model == "bb-sonnet"
      assert Decimal.equal?(result.baseline_cost_usd, usd("0.018"))
      assert result.methodology_version == 3
      assert result.inputs["baseline_basis"] == "declared_override"
      assert result.inputs["baseline_ref"] == "MSA-1"
    end
  end

  describe "settlement" do
    test "records the requested basis on the ledger fields" do
      settlement =
        Settlement.prepare(%Envelope{
          ingress_dialect: :anthropic,
          method: "POST",
          path: "/v1/messages",
          requested_at: @at,
          status: :ok,
          http_status: 200,
          stream: false,
          requested_model: "bb-opus",
          resolved_model: "bb-qwen",
          backend_id: "bb-local",
          routing_decision: %RoutingDecision{
            resolved_via: :key_default_intent,
            intent: "ixway/bb-auto"
          },
          request_body:
            Jason.encode!(%{
              "model" => "bb-opus",
              "messages" => [%{"role" => "user", "content" => "hi"}]
            }),
          response_body:
            Jason.encode!(%{
              "type" => "message",
              "role" => "assistant",
              "model" => "bb-qwen",
              "content" => [%{"type" => "text", "text" => "hello"}],
              "stop_reason" => "end_turn",
              "usage" => %{"input_tokens" => 1000, "output_tokens" => 1000}
            })
        })

      fields = settlement.fields
      assert fields.baseline_model == "bb-opus"
      assert Decimal.equal?(fields.baseline_cost_usd, usd("0.09"))
      assert Decimal.equal?(fields.cost_usd, usd("0.0002"))
      assert Decimal.equal?(fields.saving_usd, usd("0.0898"))
      assert fields.counterfactual["methodology_version"] == 4
      assert fields.counterfactual["inputs"]["baseline_basis"] == "requested"
    end
  end
end
