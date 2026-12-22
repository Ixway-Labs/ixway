defmodule Ixway.Operator.OllamaCloudPoolConfigurationTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.GatewayConfig
  alias Ixway.Pricing.CatalogRates

  @doc_path "docs/providers-ollama.md"
  @start "<!-- ollama-cloud-topology:start -->"
  @finish "<!-- ollama-cloud-topology:end -->"

  test "the documented Ollama Cloud template is accepted by the persisted topology parser" do
    assert {:ok, %{runtime: runtime, topology: canonical}} =
             template() |> GatewayConfig.preview()

    assert Enum.map(runtime[:backends], & &1.id) ==
             ["ollama-cloud-anthropic", "ollama-cloud"]

    assert Enum.all?(runtime[:backends], &(&1.engine == :cloud))
    assert Enum.all?(runtime[:backends], &is_nil(&1.cost_model))

    assert Enum.all?(runtime[:backends], &(&1.provider == :ollama_cloud))

    built = Enum.map(runtime[:backends], &Backend.from_config!/1)

    assert Enum.map(built, &Backend.req_llm_provider/1) ==
             [{:ok, :anthropic}, {:ok, :openai}]

    for id <-
          ~w(deepseek-v4-pro deepseek-v4-pro:0813 deepseek-v4.1-flash deepseek-v4.1-flash:1017) do
      assert {:ok, model} = LLMDB.model(:ollama_cloud, id)
      assert {:error, :conditional_rates} = CatalogRates.standard(model)
    end

    assert {:ok, flat} = LLMDB.model(:ollama_cloud, "glm-5.3")
    assert {:ok, %{rates: %{"input" => _}}} = CatalogRates.standard(flat)
    assert {:error, _} = LLMDB.model(:ollama_cloud, "deepseek-v4-flash:0731")

    assert canonical["intents"] == []
    assert canonical["aliases"] == []
    assert canonical["catalog_defaults"] == %{}
  end

  test "the template preserves the existing Anthropic allowlist and keeps the OpenAI expansion exact" do
    backends = Map.new(template()["backends"], &{&1["id"], &1})

    assert backends["ollama-cloud-anthropic"]["models"] == [
             "gemma4:31b",
             "deepseek-v4-flash:0731"
           ]

    assert backends["ollama-cloud"]["models"] == [
             "deepseek-v4-pro:0813",
             "glm-5.3",
             "gpt-oss:120b",
             "kimi-k2.7-code"
           ]

    refute Enum.any?(backends["ollama-cloud"]["models"], &String.contains?(&1, "*"))
  end

  defp template do
    @doc_path
    |> File.read!()
    |> String.split(@start, parts: 2)
    |> List.last()
    |> String.split(@finish, parts: 2)
    |> List.first()
    |> String.trim()
    |> String.trim_leading("```json")
    |> String.trim_trailing("```")
    |> Jason.decode!()
  end
end
