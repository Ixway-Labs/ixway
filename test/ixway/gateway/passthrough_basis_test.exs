defmodule Ixway.Gateway.PassthroughBasisTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.PassthroughBasis
  alias Ixway.Pricing.Basis

  @codex %{
    auth: :client_passthrough,
    base_url: "https://chatgpt.com/backend-api/codex",
    dialect: :responses
  }
  @claude %{
    auth: :client_passthrough,
    provider: :anthropic,
    dialect: :anthropic,
    base_url: "https://api.anthropic.com"
  }

  test "ChatGPT's Codex backend only serves plan sign-ins" do
    assert %{passthrough_cost_basis: :subscription, passthrough_plan: "chatgpt"} =
             PassthroughBasis.evidence(@codex, [{"authorization", "Bearer anything"}])

    assert PassthroughBasis.reference_provider(@codex) == :openai
  end

  test "a Claude OAuth sign-in is a plan; an API key is billed per token" do
    assert %{passthrough_plan: "claude"} =
             PassthroughBasis.evidence(@claude, [{"authorization", "Bearer sk-ant-oat01-x"}])

    assert %{passthrough_plan: "claude"} =
             PassthroughBasis.evidence(@claude, [{"Authorization", "bearer sk-ant-oat01-x"}])

    assert PassthroughBasis.evidence(@claude, [{"x-api-key", "sk-ant-api03-x"}]) == %{}
    assert PassthroughBasis.evidence(@claude, [{"authorization", "Bearer sk-ant-api03-x"}]) == %{}
    assert PassthroughBasis.evidence(@claude, []) == %{}
    assert PassthroughBasis.reference_provider(@claude) == :anthropic
  end

  test "a backend that holds its own credential is never read" do
    managed = %{@claude | auth: {:bearer, {:secret, "anthropic"}}}
    assert PassthroughBasis.evidence(managed, [{"authorization", "Bearer sk-ant-oat01-x"}]) == %{}
    assert PassthroughBasis.reference_provider(managed) == nil

    other = %{auth: :client_passthrough, provider: :openai, base_url: "https://api.openai.com/v1"}
    assert PassthroughBasis.evidence(other, [{"authorization", "Bearer sk-x"}]) == %{}
  end

  test "the evidence is what the pricing basis reads as a subscription" do
    facts = %{
      backend_id: "claude-passthrough",
      egress_path: :passthrough,
      routing_decision: %{feature_values: PassthroughBasis.evidence(@codex, [])}
    }

    assert Basis.choose(facts) == :subscription
  end
end
