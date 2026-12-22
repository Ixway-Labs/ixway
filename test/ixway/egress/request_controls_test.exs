defmodule Ixway.Egress.RequestControlsTest do
  use ExUnit.Case, async: true

  alias Elixir.ReqLLM.Context
  alias Elixir.ReqLLM.Providers.OpenAI
  alias Ixway.Dialect.OpenAIChat
  alias Ixway.Egress.{ReqLLM, Request, RequestControls}
  alias Ixway.Gateway.Backend
  alias Ixway.OpenAIStubProvider

  test "Chat fast and explicit default tiers survive OpenAI and Codex preparation" do
    for provider <- [:openai, :openai_codex], tier <- ["priority", "ultrafast", "default"] do
      {:ok, chat} =
        OpenAIChat.parse_request(%{
          "model" => "gpt-6.1-sol",
          "messages" => [],
          "service_tier" => tier
        })

      {:ok, model} = Elixir.ReqLLM.model(%{provider: provider, id: "gpt-6.1-sol"})

      base =
        if provider == :openai_codex,
          do: [
            provider_options: [
              auth_mode: :oauth,
              access_token: "synthetic",
              chatgpt_account_id: "synthetic"
            ]
          ],
          else: [api_key: "synthetic"]

      opts = RequestControls.apply(base, chat, provider, model)
      {:ok, module} = Elixir.ReqLLM.provider(provider)
      assert {:ok, prepared} = module.prepare_request(:chat, model, Context.new([]), opts)
      assert Jason.decode!(module.encode_body(prepared).body)["service_tier"] == tier
    end
  end

  @schema %{
    "type" => "object",
    "properties" => %{"answer" => %{"type" => "string"}},
    "required" => ["answer"],
    "additionalProperties" => false
  }

  test "Chat and Anthropic effort spellings reach provider preparation; invalid efforts stay absent" do
    for {dialect, body, expected} <- [
          {Ixway.Dialect.OpenAIChat,
           %{"model" => "gpt-5", "messages" => [], "reasoning_effort" => "high"}, "high"},
          {Ixway.Dialect.Anthropic,
           %{
             "model" => "gpt-5",
             "messages" => [],
             "max_tokens" => 128,
             "output_config" => %{"effort" => "high"}
           }, "high"},
          {Ixway.Dialect.Anthropic,
           %{
             "model" => "gpt-5",
             "messages" => [],
             "max_tokens" => 128,
             "output_config" => %{"effort" => "max"}
           }, nil},
          {Ixway.Dialect.Anthropic,
           %{
             "model" => "gpt-5.6-sol",
             "messages" => [],
             "max_tokens" => 128,
             "output_config" => %{"effort" => "max"}
           }, "max"},
          {Ixway.Dialect.OpenAIChat,
           %{"model" => "gpt-6-astra", "messages" => [], "reasoning_effort" => "none"}, nil}
        ] do
      {:ok, chat} = dialect.parse_request(body)
      {:ok, model} = Elixir.ReqLLM.model(%{provider: :openai, id: body["model"]})
      opts = RequestControls.apply([api_key: "synthetic"], chat, :openai, model)

      {:ok, request} =
        OpenAI.attach_stream(
          model,
          Context.new([]),
          opts,
          Ixway.Finch
        )

      wire = Jason.decode!(request.body)
      assert (wire["reasoning_effort"] || get_in(wire, ["reasoning", "effort"])) == expected

      invalid = %{chat | ext: %{"reasoning_effort" => "not-an-effort"}}
      opts = RequestControls.apply([], invalid, :openai, model)
      refute Keyword.has_key?(opts, :reasoning_effort)
    end
  end

  test "Responses controls reach a translated Chat upstream in both modes" do
    url = OpenAIStubProvider.start(notify: self())

    for stream <- [false, true] do
      body = %{
        "model" => "gpt-5",
        "input" => "Return an answer",
        "stream" => stream,
        "service_tier" => "priority",
        "reasoning" => %{"effort" => "high"},
        "parallel_tool_calls" => false,
        "text" => %{
          "format" => %{
            "type" => "json_schema",
            "name" => "answer",
            "strict" => true,
            "schema" => @schema
          }
        }
      }

      request = %Request{
        method: "POST",
        url: url <> "/v1/chat/completions",
        headers: [],
        body: Jason.encode!(body),
        parsed_body: body,
        ingress_dialect: :responses,
        target_model: "gpt-5",
        stream: stream,
        receive_timeout: 15_000,
        backend: %Backend{
          id: "controls",
          provider: :openai,
          dialect: :openai_chat,
          base_url: url,
          auth: :none,
          provider_options: [service_tier: "ultrafast"],
          models: ["gpt-5"]
        }
      }

      assert {:ok, _, _} = ReqLLM.execute(request, Plug.Test.conn(:post, "/v1/responses", ""))
      assert_receive {:openai_stub_hit, _, %{body: raw}}
      upstream = Jason.decode!(raw)
      assert upstream["reasoning_effort"] == "high"
      assert upstream["service_tier"] == "priority"
      assert upstream["parallel_tool_calls"] == false

      assert upstream["response_format"] == %{
               "type" => "json_schema",
               "json_schema" => %{"name" => "answer", "strict" => true, "schema" => @schema}
             }
    end
  end
end
