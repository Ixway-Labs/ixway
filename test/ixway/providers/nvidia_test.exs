defmodule Ixway.Providers.NvidiaTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.{Backend, ModelCatalog}
  alias Ixway.Operator.{GatewayConfig, GatewayEditor, ModelDiscovery, ProviderAuth}
  alias Ixway.Providers.Nvidia

  @chat "nvidia/llama-3.1-nemotron-70b-instruct"
  @unknown "example/new-chat-model"

  test "application startup registers the executable adapter without rewriting catalogue facts" do
    assert {:ok, Nvidia} = ReqLLM.provider(:nvidia)
    assert :nvidia in ReqLLM.Providers.list()
    assert Nvidia.default_base_url() == "https://integrate.api.nvidia.com/v1"
    assert Nvidia.default_env_key() == "NVIDIA_API_KEY"
    assert {:ok, model} = LLMDB.model(:nvidia, @chat)
    assert model.catalog_only
    assert model.provider == :nvidia
  end

  test "registration does not expose embedding or other non-chat operations" do
    for operation <- [:embed, :image, :rerank] do
      assert {:error, %ArgumentError{message: message}} =
               Nvidia.prepare_request(operation, nil, "input", [])

      assert message =~ "supports chat"
    end
  end

  test "the hosted Chat endpoint defaults and accepts either root or v1 without duplication" do
    for url <- [nil, "https://integrate.api.nvidia.com", "https://integrate.api.nvidia.com/v1/"] do
      backend =
        Backend.from_config!(%{
          id: "nvidia-address",
          provider: :nvidia,
          dialect: :openai_chat,
          base_url: url,
          models: [@chat]
        })

      assert backend.base_url == "https://integrate.api.nvidia.com"
      assert Backend.logical_provider(backend) == :nvidia
      assert Backend.req_llm_provider(backend) == {:ok, :nvidia}
      assert Backend.served_models(backend) == [@chat]
    end

    native = Backend.from_config!(%{id: "nvidia-native", provider: :nvidia, models: [@chat]})
    assert native.base_url == nil
    assert native.dialect == nil
    assert Backend.req_llm_provider(native) == {:ok, :nvidia}
  end

  test "normal editor setup preserves NVIDIA identity, slash IDs and separate credential scheme" do
    params = %{
      "id" => "nvidia-editor",
      "provider" => "nvidia",
      "dialect" => "openai_chat",
      "base_url" => "https://integrate.api.nvidia.com/v1",
      "engine" => "cloud",
      "models" => @chat,
      "auth" => "env",
      "credential_env" => "NVIDIA_API_KEY"
    }

    assert ProviderAuth.recommended(params) == "bearer"
    assert ProviderAuth.default_source(params) == "new_secret"
    assert {:ok, document} = GatewayEditor.add_backend(%{}, params)
    assert hd(document["backends"])["auth"] == %{"type" => "bearer", "env" => "NVIDIA_API_KEY"}
    [backend] = GatewayConfig.to_runtime!(document)[:backends]
    assert backend.provider == :nvidia
    assert backend.auth == {:bearer, {:env, "NVIDIA_API_KEY"}}
    assert backend.models == [@chat]
  end

  test "catalogue enumeration is chat-only and an unlisted selection requires confirmation" do
    backend = Backend.from_config!(%{id: "nvidia-catalogue", provider: :nvidia})
    ids = Backend.served_models(backend)
    assert @chat in ids
    refute "baai/bge-m3" in ids
    refute "black-forest-labs/flux.1-dev" in ids

    assert Enum.all?(ids, fn id ->
             {:ok, model} = LLMDB.model(:nvidia, id)
             get_in(model.capabilities, [:chat]) == true
           end)

    explicit =
      Backend.from_config!(%{id: "nvidia-explicit", provider: :nvidia, models: [@unknown]})

    assert Backend.models(explicit) == [@unknown]
    assert Backend.served_models(explicit) == []
    refute Backend.serves?(explicit, @chat)
    assert %{source: "Unknown", capabilities: []} = ModelDiscovery.suggestion(explicit, @unknown)

    assert %{source: "Bundled catalogue", capabilities: caps} =
             ModelDiscovery.suggestion(backend, @chat)

    assert "completion" in caps
    assert "tools" in caps
  end

  test "a custom NVIDIA endpoint keeps logical provider identity and operator capability provenance" do
    config = [
      backends: [
        %{
          id: "nvidia-declared-contract",
          base_url: "https://nim.example",
          provider: :nvidia,
          dialect: :openai_chat,
          models: [@unknown],
          auth: :none
        }
      ],
      declared_capabilities: [
        %{
          backend: "nvidia-declared-contract",
          model: @unknown,
          capabilities: [:completion, :tools],
          class: :standard
        }
      ]
    ]

    entries = Map.new(ModelCatalog.entries(config), &{&1["id"], &1})
    qualified = entries["nvidia:" <> @unknown]
    assert qualified["ixway_provider"] == "nvidia"

    assert qualified["ixway_capabilities"]["tools"] == %{
             "status" => "supported",
             "provenance" => ["declared"]
           }

    assert entries[@unknown]["ixway_provider"] == "nvidia"

    unknown =
      config
      |> Keyword.put(:declared_capabilities, [])
      |> ModelCatalog.entries()
      |> Enum.find(&(&1["id"] == "nvidia:" <> @unknown))

    assert unknown["ixway_capabilities"]["tools"] == %{
             "status" => "unknown",
             "provenance" => ["unknown"]
           }
  end
end
