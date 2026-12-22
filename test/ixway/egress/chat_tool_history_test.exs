defmodule Ixway.Egress.ChatToolHistoryTest do
  @moduledoc """
  A Chat Completions conversation that already contains a tool round trip,
  translated onto a Codex (`/v1/responses`) upstream (ADR-0113).

  This is the half ADR-0112 did not reach. It fixed tool *definitions*, so the
  first call went out — and then the next turn, carrying `assistant.tool_calls`
  plus the `role: "tool"` answer, reached the model with **neither**:
  `Egress.ReqLLM.project_message/1` matches `role in ["user", "assistant"]`
  over Anthropic-shaped blocks, so the tool message fell to the catch-all and
  was dropped as an `:unknown_block` loss, and the assistant turn — whose
  `content` is `""` on the wire when it calls a tool — became an empty text
  message. The model could not see that its call had been answered, so it
  emitted the same call again: an agent loop that never terminates, behind a
  well-formed 200.

  ## Why this drives the encoder rather than a stub upstream

  The reported path needs ReqLLM's Responses surface, and ixway reaches it only
  through `:openai_codex` — `maybe_pin_wire_protocol/3` pins `openai_chat` for
  every backend served by the plain `:openai` provider, so no stub on this
  machine can stand in for a Codex host: that provider's Bearer is
  specifically OAuth and it refuses a dummy credential before opening a socket
  (ADR-0110). So the assertions below run the **real** ReqLLM codex encoder
  over the **real** context ixway builds, and compare the bytes it produces.

  That is the whole translation except the socket. What it does not establish
  is a live Codex account answering: that leg is a roadmap gate and needs an
  owned canary account.
  """
  use ExUnit.Case, async: true

  alias Ixway.Dialect.OpenAIChat
  alias Ixway.Egress
  alias Ixway.Egress.Result
  alias Ixway.Gateway.Backend
  alias Ixway.OpenAIStubProvider
  alias ReqLLM.Providers.OpenAICodex

  @model "gpt-5-codex"
  @call_id "call_Xy9AbCdEf"
  @result ~s({"temp_c":17,"summary":"drizzle"})

  # The client's second turn: the tool round trip is now history, exactly as an
  # agent harness replays it.
  defp chat_body do
    %{
      "model" => @model,
      "messages" => [
        %{"role" => "user", "content" => "What is the weather in Paris?"},
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [
            %{
              "id" => @call_id,
              "type" => "function",
              "function" => %{"name" => "get_weather", "arguments" => ~s({"city":"Paris"})}
            }
          ]
        },
        %{"role" => "tool", "tool_call_id" => @call_id, "content" => @result}
      ],
      "tools" => [
        %{
          "type" => "function",
          "function" => %{
            "name" => "get_weather",
            "description" => "Weather for a city",
            "parameters" => %{
              "type" => "object",
              "properties" => %{"city" => %{"type" => "string"}}
            }
          }
        }
      ]
    }
  end

  # The bytes ixway would put on the wire: its own ingress projection and
  # context build, then ReqLLM's codex encoder, which is what a Codex backend
  # is served by.
  defp upstream_body do
    assert {:ok, chat} = OpenAIChat.parse_request(chat_body())
    context = Egress.ReqLLM.build_context(chat)

    assert {:ok, request} =
             OpenAICodex.prepare_request(:chat, "openai_codex:" <> @model, context,
               tools: Egress.ReqLLM.project_tools(chat.tools),
               # What `Egress.ReqLLM.credential_options/3` hands this provider
               # for a Codex subscription: a Bearer that is specifically OAuth.
               # A placeholder is enough — nothing here opens a socket.
               auth_mode: :oauth,
               access_token: "test-oauth-token",
               # The account this subscription is billed to, which the managed
               # path resolves per request (ADR-0099). A placeholder, for the
               # same reason.
               provider_options: [chatgpt_account_id: "acct-test"]
             )

    %{body: raw} = OpenAICodex.encode_body(request)
    Jason.decode!(raw)
  end

  defp items, do: upstream_body() |> Map.fetch!("input")

  describe "the tool round trip on the wire" do
    test "goes out as function_call and function_call_output sharing one call_id" do
      items = items()

      call = Enum.find(items, &(&1["type"] == "function_call"))
      output = Enum.find(items, &(&1["type"] == "function_call_output"))

      # The call the assistant made. Absent entirely before ADR-0113.
      assert call, "no function_call item reached upstream: #{inspect(items)}"
      assert call["name"] == "get_weather"
      assert Jason.decode!(call["arguments"]) == %{"city" => "Paris"}

      # The answer. Also absent entirely before ADR-0113.
      assert output, "no function_call_output item reached upstream: #{inspect(items)}"
      assert output["output"] =~ "drizzle"

      # The linkage itself, which is the whole defect: two items, one id, in
      # that order. Either alone leaves the model unable to see that its call
      # was answered, and it calls again.
      assert call["call_id"] == @call_id
      assert output["call_id"] == @call_id

      assert Enum.find_index(items, &(&1["type"] == "function_call")) <
               Enum.find_index(items, &(&1["type"] == "function_call_output"))
    end

    test "the result is not smuggled in as prose, which would look forwarded and still loop" do
      # A projection that gave up on the linkage and appended the result as
      # text would satisfy a token count — the reported symptom was
      # `prompt_tokens` 140 against 146, close enough to read as "the messages
      # are forwarded" — and would still loop, because a tool result the model
      # cannot attribute to its own call is not an answer.
      texts =
        for item <- items(),
            item["type"] in [nil, "message"],
            part <- List.wrap(item["content"]),
            is_map(part),
            is_binary(part["text"]),
            do: part["text"]

      refute Enum.any?(texts, &String.contains?(&1, "drizzle"))
    end

    test "the user's own turn still reaches the model" do
      texts =
        for item <- items(),
            part <- List.wrap(item["content"]),
            is_map(part),
            is_binary(part["text"]),
            do: part["text"]

      assert Enum.any?(texts, &String.contains?(&1, "weather in Paris"))
    end

    test "a same-dialect translated backend gets the round trip back in OpenAI's own spelling" do
      # The projection is a detour through Anthropic's vocabulary even when the
      # body came from OpenAI and is going to OpenAI, so the identity has to
      # hold: nothing renamed, nothing dropped, the id intact. This is also the
      # breadth check — the defect was never Codex-specific, it was every
      # translated backend, and comparing a Responses upstream against a Chat
      # one is what made it look like a Codex problem.
      base_url = OpenAIStubProvider.start(notify: self())

      request = %Egress.Request{
        method: "POST",
        url: base_url <> "/v1/chat/completions",
        headers: [],
        body: Jason.encode!(chat_body()),
        backend: %Backend{
          id: "stub-openai",
          dialect: :openai_chat,
          base_url: base_url,
          auth: :none,
          models: [@model]
        },
        parsed_body: chat_body(),
        ingress_dialect: :openai_chat,
        target_model: @model,
        stream: false,
        receive_timeout: 15_000
      }

      assert {:ok, _conn, %Result{}} =
               Egress.ReqLLM.execute(request, Plug.Test.conn(:post, "/v1/chat/completions", ""))

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      messages = Jason.decode!(raw)["messages"]

      assert call = Enum.find(messages, &(&1["tool_calls"] not in [nil, []]))
      assert [%{"id" => id, "function" => %{"name" => "get_weather"}}] = call["tool_calls"]
      assert id == @call_id

      assert answer = Enum.find(messages, &(&1["role"] == "tool"))
      assert answer["tool_call_id"] == @call_id
      assert answer["content"] =~ "drizzle"
    end

    test "the tool definition rides along, so the model may call it again" do
      body = upstream_body()

      names =
        for item <- List.wrap(body["input"]),
            item["type"] == "additional_tools",
            tool <- List.wrap(item["tools"]),
            do: tool["name"]

      declared = names ++ Enum.map(List.wrap(body["tools"]), & &1["name"])

      assert "get_weather" in declared
    end
  end
end
