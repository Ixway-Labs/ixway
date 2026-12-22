defmodule IxwayWeb.Configure.ProvidersWizardPresetsTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.{Backend, SubscriptionPool}
  alias Ixway.Operator.{GatewayConfig, GatewayEditor, ProviderAuth}
  alias IxwayWeb.Configure.ProvidersWizard

  # {preset, wire header, API base the raw path and translation share}
  @expected %{
    "groq" => {"authorization", "https://api.groq.com/openai/v1"},
    "deepseek" => {"authorization", "https://api.deepseek.com"},
    "xai" => {"authorization", "https://api.x.ai/v1"},
    "mistral" => {"authorization", "https://api.mistral.ai/v1"},
    "fireworks" => {"authorization", "https://api.fireworks.ai/inference/v1"},
    "cerebras" => {"authorization", "https://api.cerebras.ai/v1"},
    "together" => {"authorization", "https://api.together.ai/v1"},
    "deepinfra" => {"authorization", "https://api.deepinfra.com/v1/openai"},
    "huggingface" => {"authorization", "https://router.huggingface.co/v1"},
    "moonshot" => {"authorization", "https://api.moonshot.ai/v1"},
    "zai" => {"authorization", "https://api.z.ai/api/paas/v4"},
    "minimax" => {"authorization", "https://api.minimax.io/v1"},
    "alibaba" => {"authorization", "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"},
    "cohere" => {"authorization", "https://api.cohere.ai/compatibility/v1"},
    "sambanova" => {"authorization", "https://api.sambanova.ai/v1"},
    "nebius" => {"authorization", "https://api.tokenfactory.nebius.com/v1"},
    "novita" => {"authorization", "https://api.novita.ai/openai/v1"},
    "baseten" => {"authorization", "https://inference.baseten.co/v1"},
    "perplexity" => {"authorization", "https://api.perplexity.ai/orchestrator/v1"},
    "gemini" => {"authorization", "https://generativelanguage.googleapis.com/v1beta/openai"},
    "ollama_cloud" => {"authorization", "https://ollama.com/v1"},
    "bedrock_openai" =>
      {"authorization", "https://bedrock-runtime.us-east-1.amazonaws.com/openai/v1"},
    "azure_v1" => {"api-key", "https://example.openai.azure.com/openai/v1"}
  }

  test "every hosted preset is listed once and only on the cloud tab" do
    ids = Enum.map(ProvidersWizard.more_kinds("cloud"), & &1.id)
    assert Enum.sort(ids) == Enum.sort(Map.keys(@expected))
    assert ProvidersWizard.more_kinds("local") == []
    assert MapSet.disjoint?(MapSet.new(ids), MapSet.new(ProvidersWizard.kinds(), & &1.id))
  end

  test "plan presets build subscription backends with their own credential, model and product" do
    expected = [
      {"ollama-cloud", "https://ollama.com/v1", "ollama_cloud:cloud"},
      {"zai-coding-plan", "https://api.z.ai/api/coding/paas/v4", "zai:coding-plan"},
      {"minimax-m-plan", "https://api.minimax.io/v1", "minimax:m-plan"},
      {"opencode-go", "https://opencode.ai/inference/go/openai/v1", "opencode_go:go"}
    ]

    for {id, base, type} <- expected do
      assert kind = ProvidersWizard.kind(id, "subscriptions")
      refute ProvidersWizard.kind(id, "cloud")

      params = ProvidersWizard.start(kind, [], "subscriptions") |> Map.put("auth", "env")
      refute ProvidersWizard.can_follow?(params)
      assert {:ok, document} = GatewayEditor.add_backend(%{}, params)
      [config] = GatewayConfig.to_runtime!(document)[:backends]
      backend = Backend.from_config!(config)
      assert Backend.api_base_url(backend) == base
      assert backend.auth == {:bearer, {:env, kind.fields["credential_env"]}}
      assert backend.models == [kind.fields["models"]]
      assert SubscriptionPool.type(backend) == type
      assert Backend.req_llm_provider(backend) == {:ok, :openai}
    end
  end

  for {id, {header, api_base}} <- @expected do
    test "#{id} builds a backend with its documented API base and credential" do
      kind = ProvidersWizard.kind(unquote(id))
      assert kind.fields["dialect"] == "openai_chat"
      assert kind.fields["credential_env"] =~ ~r/\A[A-Z][A-Z0-9_]+\z/

      base_url =
        if kind.fields["base_url"] == "",
          do: "https://example.openai.azure.com/openai",
          else: kind.fields["base_url"]

      params =
        ProvidersWizard.start(kind, [], "cloud")
        |> Map.merge(%{
          "base_url" => base_url,
          "auth" => "env",
          "credential_env" => kind.fields["credential_env"],
          "models" => "example-model"
        })

      assert {:ok, document} = GatewayEditor.add_backend(%{}, params)
      [config] = GatewayConfig.to_runtime!(document)[:backends]
      backend = Backend.from_config!(config)

      assert Backend.api_base_url(backend) == unquote(api_base)

      assert backend.auth ==
               {String.to_existing_atom(ProviderAuth.recommended(params)),
                {:env, kind.fields["credential_env"]}}

      {kind_atom, _env} = backend.auth
      literal = Backend.from_config!(%{config | auth: {kind_atom, "synthetic"}})
      assert {:headers, [{unquote(header), _value}]} = Backend.resolve_auth(literal)

      # Translation reaches the same API with an OpenAI-shaped encoder.
      {:ok, transport} = Backend.req_llm_provider(backend)
      refute transport in [:google, :cohere, :azure, :amazon_bedrock, :anthropic, :openai_codex]
    end
  end
end
