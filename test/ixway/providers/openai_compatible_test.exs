defmodule Ixway.Providers.OpenAICompatibleTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.GatewayConfig

  test "catalogue identities retain their routing identity without registering adapters" do
    for id <-
          ~w(togetherai deepinfra huggingface baseten sambanova nebius novita_ai ollama_cloud)a do
      config =
        GatewayConfig.runtime_backend!(%{
          "id" => "host",
          "provider" => to_string(id),
          "dialect" => "openai_chat",
          "base_url" => "https://example.com"
        })

      backend = Backend.from_config!(config)
      assert Backend.logical_provider(backend) == id
      assert Backend.served_models(backend) != []
      expected = if id in ReqLLM.Providers.list(), do: id, else: :openai
      assert Backend.req_llm_provider(backend) == {:ok, expected}
    end
  end

  test "boot preserves Together AI structured generation for other ReqLLM callers" do
    plug = fn conn ->
      Req.Test.json(conn, %{
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "tool_calls" => [
                %{
                  "id" => "call-1",
                  "type" => "function",
                  "function" => %{
                    "name" => "structured_output",
                    "arguments" => ~s({"name":"Ada"})
                  }
                }
              ]
            },
            "finish_reason" => "tool_calls"
          }
        ]
      })
    end

    assert {:ok, %{object: %{"name" => "Ada"}}} =
             ReqLLM.generate_object(
               "togetherai:deepseek-ai/DeepSeek-R1",
               "Return a name",
               [name: [type: :string, required: true]],
               api_key: "offline",
               max_retries: 0,
               req_http_options: [plug: plug]
             )
  end

  test "native catalogue execution follows supported text contracts" do
    backend = Backend.from_config!(%{id: "native", provider: :togetherai})
    assert Backend.req_llm_provider(backend) == {:ok, :togetherai}
    assert "deepseek-ai/DeepSeek-R1" in Backend.served_models(backend)
    assert Backend.default_base_url(:togetherai) =~ "https://"

    descriptive =
      Enum.find(LLMDB.providers(), &(&1.catalog_only and &1.id not in ReqLLM.Providers.list()))

    assert descriptive

    assert_raise ArgumentError, ~r/explicit wire format/, fn ->
      Backend.from_config!(%{id: "descriptive", provider: descriptive.id})
    end
  end
end
