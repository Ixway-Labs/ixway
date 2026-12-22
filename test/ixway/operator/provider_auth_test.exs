defmodule Ixway.Operator.ProviderAuthTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.{GatewayConfig, GatewayEditor, ProviderAuth}

  test "every installed provider has a reviewed credential default" do
    assert Enum.sort(ProviderAuth.reviewed_providers()) ==
             Enum.sort(Enum.map(ReqLLM.Providers.list(), &to_string/1))
  end

  test "provider defaults survive topology decoding and produce the expected wire header" do
    exceptions = %{
      "anthropic" => {"api_key", "x-api-key"},
      "azure" => {"azure_api_key", "api-key"},
      "google" => {"google_api_key", "x-goog-api-key"},
      "elevenlabs" => {"elevenlabs_api_key", "xi-api-key"}
    }

    for provider <- Enum.map(ReqLLM.Providers.list(), &to_string/1) do
      {scheme, header} = Map.get(exceptions, provider, {"bearer", "authorization"})

      params = %{
        "id" => "review-" <> provider,
        "provider" => provider,
        "engine" => "cloud",
        "base_url" => "https://provider.example",
        "models" => "test-model",
        "auth" => "secret",
        "secret" => "synthetic-credential"
      }

      assert {:ok, document} = GatewayEditor.add_backend(%{}, params)
      assert hd(document["backends"])["auth"]["type"] == scheme
      config = document |> GatewayConfig.to_runtime!() |> Keyword.fetch!(:backends) |> hd()
      {kind, _source} = config.auth
      backend = Backend.from_config!(%{config | auth: {kind, "synthetic-key"}})
      value = if header == "authorization", do: "Bearer synthetic-key", else: "synthetic-key"
      assert Backend.resolve_auth(backend) == {:headers, [{header, value}]}
    end
  end

  test "Azure families and compatible endpoints have explicit recommendations" do
    assert ProviderAuth.recommended(%{"provider" => "google", "dialect" => "openai_chat"}) ==
             "bearer"

    assert ProviderAuth.recommended(%{
             "provider" => "",
             "dialect" => "anthropic",
             "base_url" => "https://ollama.com"
           }) == "bearer"

    assert ProviderAuth.recommended(%{"provider" => "azure", "dialect" => "anthropic"}) ==
             "api_key"

    assert ProviderAuth.recommended(%{
             "provider" => "azure",
             "base_url" => "https://example.services.ai.azure.com/models"
           }) == "bearer"

    assert ProviderAuth.recommended(%{"provider" => "", "dialect" => "openai_chat"}) == "bearer"
    assert ProviderAuth.recommended(%{"provider" => "", "dialect" => "anthropic"}) == "api_key"
    assert {:error, _} = ProviderAuth.scheme(%{"provider" => "custom"})

    assert {:ok, "api_key"} =
             ProviderAuth.scheme(%{"provider" => "custom", "auth_scheme" => "api_key"})

    assert {:error, _} = ProviderAuth.scheme(%{"auth_scheme" => "arbitrary-header"})
  end

  test "native credential chains and unauthenticated local servers are separate from API keys" do
    for provider <- ~w(amazon_bedrock google_vertex github_copilot openai_codex),
        do: assert(ProviderAuth.default_source(%{"provider" => provider}) == "provider")

    assert ProviderAuth.default_source(%{"provider" => "ollama", "engine" => "ollama"}) == "none"

    assert ProviderAuth.default_source(%{"provider" => "ollama", "engine" => "cloud"}) ==
             "new_secret"

    assert ProviderAuth.default_source(%{
             "provider" => "ollama",
             "engine" => "ollama",
             "base_url" => "https://ollama.com"
           }) == "new_secret"

    assert {:error, _} =
             GatewayEditor.add_backend(%{}, %{
               "id" => "invalid-chain",
               "provider" => "ollama",
               "dialect" => "openai_chat",
               "auth" => "provider"
             })
  end
end
