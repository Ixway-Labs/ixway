defmodule Ixway.Gateway.BackendApiPathTest do
  @moduledoc """
  Where a raw-dialect backend's operations live (`api_prefix`, trailing `/v1`
  normalization), which encoder translation uses for it, and the two defects
  a provider-coverage review found (provider-less Responses transport; JSON
  credentials without `models`).
  """
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.GatewayConfig

  defp build(overrides) do
    %{id: "api-path", dialect: :openai_chat, base_url: "https://api.example.com"}
    |> Map.merge(Map.new(overrides))
    |> Backend.from_config!()
  end

  describe "api_prefix and the API base" do
    test "the default prefix is /v1 and a base pasted with /v1 is not doubled" do
      for url <- [
            "https://api.example.com",
            "https://api.example.com/v1",
            "https://api.example.com/v1/"
          ] do
        backend = build(base_url: url)
        assert backend.base_url in ["https://api.example.com", "https://api.example.com/"]
        assert backend.api_prefix == nil
        assert Backend.api_base_url(backend) == "https://api.example.com/v1"
      end
    end

    test "a base that does not end in the prefix is kept byte for byte" do
      assert build(base_url: "https://api.example.com/").base_url == "https://api.example.com/"

      assert build(base_url: "https://openrouter.ai/api").base_url == "https://openrouter.ai/api"
    end

    test "a declared prefix replaces /v1 and a base pasted with it is trimmed" do
      for url <- [
            "https://api.z.ai",
            "https://api.z.ai/api/paas/v4",
            "https://api.z.ai/api/paas/v4/"
          ] do
        backend = build(base_url: url, api_prefix: "/api/paas/v4/")
        assert backend.base_url == "https://api.z.ai"
        assert backend.api_prefix == "/api/paas/v4"
        assert Backend.api_base_url(backend) == "https://api.z.ai/api/paas/v4"
      end
    end

    test "/ means operations sit directly under base_url" do
      for prefix <- ["/", ""] do
        backend = build(base_url: "https://api.deepseek.com", api_prefix: prefix)
        assert backend.api_prefix == ""
        assert Backend.api_base_url(backend) == "https://api.deepseek.com"
      end
    end

    test "an explicit /v1 is the default" do
      assert build(api_prefix: "/v1").api_prefix == nil
    end

    test "an Anthropic base its SDK takes loses a pasted /v1 and refuses a prefix" do
      backend = build(dialect: :anthropic, base_url: "https://api.deepseek.com/anthropic/v1")
      assert backend.base_url == "https://api.deepseek.com/anthropic"

      assert_raise ArgumentError, ~r/api_prefix applies only/, fn ->
        build(dialect: :anthropic, api_prefix: "/anthropic")
      end
    end

    test "a provider-native backend refuses a prefix" do
      assert_raise ArgumentError, ~r/api_prefix applies only/, fn ->
        build(dialect: nil, provider: :openai, api_prefix: "/v2")
      end
    end

    test "malformed prefixes are refused at construction" do
      for prefix <- ["v1", "/a b", "/../v1", "/v1?x=1", "/v1#f", "//v1", 7] do
        assert_raise ArgumentError, ~r/api_prefix/, fn -> build(api_prefix: prefix) end
      end
    end

    test "every dialect operation path follows the declared prefix, chat or not" do
      default = build([])
      zai = build(base_url: "https://api.z.ai", api_prefix: "/api/paas/v4")
      deepseek = build(base_url: "https://api.deepseek.com", api_prefix: "/")

      for {path, operation} <- [
            {"/v1/chat/completions", "/chat/completions"},
            {"/v1/completions", "/completions"},
            {"/v1/responses", "/responses"},
            {"/v1/embeddings", "/embeddings"}
          ] do
        assert Backend.upstream_path(default, path) == path
        assert Backend.upstream_path(zai, path) == "/api/paas/v4" <> operation
        assert Backend.upstream_path(deepseek, path) == operation
      end

      codex =
        build(
          dialect: :responses,
          base_url: "https://chatgpt.com/backend-api/codex",
          upstream_path: "/responses"
        )

      assert Backend.upstream_path(codex, "/v1/responses") == "/responses"
    end

    test "upstream_path owns the whole path, so its base_url is left as written" do
      backend =
        build(
          dialect: :responses,
          base_url: "https://chatgpt.com/backend-api/codex/v1",
          upstream_path: "/responses"
        )

      assert backend.base_url == "https://chatgpt.com/backend-api/codex/v1"
    end

    test "the persisted topology round-trips api_prefix" do
      document = %{
        "backends" => [
          %{
            "id" => "gemini-compat",
            "provider" => "google",
            "dialect" => "openai_chat",
            "transport_provider" => "openai",
            "base_url" => "https://generativelanguage.googleapis.com/v1beta/openai",
            "api_prefix" => "/v1beta/openai",
            "auth" => %{"type" => "bearer", "env" => "GEMINI_API_KEY"},
            "models" => ["gemini-2.5-flash-lite"]
          }
        ]
      }

      assert {:ok, %{runtime: runtime, topology: topology}} = GatewayConfig.preview(document)
      assert hd(topology["backends"])["api_prefix"] == "/v1beta/openai"
      backend = runtime[:backends] |> hd() |> Backend.from_config!()
      assert backend.base_url == "https://generativelanguage.googleapis.com"

      assert Backend.api_base_url(backend) ==
               "https://generativelanguage.googleapis.com/v1beta/openai"

      assert {:error, message} =
               document
               |> put_in(["backends", Access.at(0), "api_prefix"], "no-slash")
               |> GatewayConfig.validate()

      assert message =~ "api_prefix"
    end
  end

  describe "translation transport" do
    # A provider-less Responses backend inferred the Codex transport, which
    # posts `/codex/responses` with Codex shaping.
    test "a provider-less Responses server is translated through OpenAI Responses" do
      for url <- ["http://localhost:8000", "https://api.deepinfra.com"] do
        backend = build(dialect: :responses, base_url: url, models: ["m"])
        assert Backend.req_llm_provider(backend) == {:ok, :openai}
      end
    end

    test "ChatGPT's Codex backend keeps the Codex encoder" do
      backend =
        build(
          dialect: :responses,
          base_url: "https://chatgpt.com/backend-api/codex",
          upstream_path: "/responses",
          models: ["gpt-5.5"]
        )

      assert Backend.req_llm_provider(backend) == {:ok, :openai_codex}
    end

    test "a catalogue identity speaks its backend's declared wire" do
      chat = build(provider: :togetherai, dialect: :openai_chat, models: ["m"])
      assert Backend.req_llm_provider(chat) == {:ok, :openai}

      anthropic = build(provider: :togetherai, dialect: :anthropic, models: ["m"])
      assert Backend.req_llm_provider(anthropic) == {:ok, :anthropic}
      assert Backend.logical_provider(anthropic) == :togetherai

      responses = build(provider: :huggingface, dialect: :responses, models: ["m"])
      assert Backend.req_llm_provider(responses) == {:ok, :openai}

      explicit =
        build(
          provider: :togetherai,
          dialect: :anthropic,
          transport_provider: :openai,
          models: ["m"]
        )

      assert Backend.req_llm_provider(explicit) == {:ok, :openai}
    end

    test "a ReqLLM-native provider keeps its own adapter" do
      backend = build(provider: :deepseek, dialect: :anthropic, models: ["deepseek-flash"])
      assert Backend.req_llm_provider(backend) == {:ok, :deepseek}
    end
  end

  describe "JSON credential pools" do
    # The decoder defaulted an omitted `models` to `["*"]`, which `Backend`
    # refuses as a model pattern.
    test "a credential without models serves every model the backend serves" do
      document = %{
        "backends" => [
          %{
            "id" => "pooled",
            "dialect" => "openai_chat",
            "base_url" => "https://api.example.com",
            "models" => ["a", "b"],
            "credentials" => [
              %{"id" => "one", "auth" => %{"type" => "bearer", "env" => "POOL_KEY_ONE"}},
              %{
                "id" => "two",
                "models" => ["b"],
                "auth" => %{"type" => "bearer", "env" => "POOL_KEY_TWO"}
              }
            ]
          }
        ]
      }

      assert {:ok, %{runtime: runtime}} = GatewayConfig.preview(document)
      backend = runtime[:backends] |> hd() |> Backend.from_config!()
      assert [%{id: "one", models: []}, %{id: "two", models: ["b"]}] = backend.credentials
    end
  end
end
