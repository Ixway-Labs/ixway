defmodule Ixway.Egress.ResponsesTranslationTest do
  @moduledoc """
  Codex ingress served by a non-Responses backend — the path that makes
  "route your agent to a local model" true for Codex rather than aspirational.

  Drives the real ReqLLM stack against a local OpenAI-dialect stub, so what
  is under test is the whole translation: a `responses-lite` body projected
  into the normalized struct, executed as Chat Completions, and re-encoded
  as Responses SSE on the way back.
  """
  use ExUnit.Case, async: true

  alias Ixway.Dialect.SSE
  alias Ixway.Egress
  alias Ixway.Egress.Result
  alias Ixway.Gateway.Backend
  alias Ixway.OpenAIStubProvider

  @model "llama-3.1-8b"
  @fixture "test/support/fixtures/codex_wire/codex_turn2_request.json"

  defp backend(base_url) do
    %Backend{
      id: "stub-openai",
      dialect: :openai_chat,
      base_url: base_url,
      auth: :none,
      models: [@model]
    }
  end

  defp egress_request(base_url, parsed_body) do
    %Egress.Request{
      method: "POST",
      url: base_url <> "/v1/responses",
      headers: [],
      body: Jason.encode!(parsed_body),
      backend: backend(base_url),
      parsed_body: parsed_body,
      ingress_dialect: :responses,
      target_model: parsed_body["model"],
      stream: parsed_body["stream"] == true,
      receive_timeout: 15_000
    }
  end

  # The shape Codex sends: instructions as developer messages, tools nested
  # under `additional_tools`, turns as `input` items.
  defp codex_body(overrides \\ %{}) do
    Map.merge(
      %{
        "model" => @model,
        "input" => [
          %{
            "type" => "additional_tools",
            "role" => "developer",
            "tools" => [
              %{
                "type" => "namespace",
                "name" => "functions",
                "tools" => [
                  %{
                    "type" => "function",
                    "name" => "get_weather",
                    "description" => "Weather for a city",
                    "parameters" => %{
                      "type" => "object",
                      "properties" => %{"city" => %{"type" => "string"}}
                    }
                  }
                ]
              }
            ]
          },
          %{
            "type" => "message",
            "role" => "developer",
            "content" => [%{"type" => "input_text", "text" => "You are terse."}]
          },
          %{
            "type" => "message",
            "role" => "user",
            "content" => [%{"type" => "input_text", "text" => "Say hello"}]
          }
        ],
        "store" => false
      },
      overrides
    )
  end

  defp client_conn, do: Plug.Test.conn(:post, "/v1/responses", "")

  describe "what reaches the backend" do
    test "the developer message becomes system and the user turn survives" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, codex_body())

      assert {:ok, _conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())

      assert_receive {:openai_stub_hit, _scenario, %{body: body}}
      upstream = Jason.decode!(body)

      roles = Enum.map(upstream["messages"], & &1["role"])
      assert "system" in roles
      assert "user" in roles

      system = Enum.find(upstream["messages"], &(&1["role"] == "system"))
      assert system["content"] =~ "You are terse."

      user = Enum.find(upstream["messages"], &(&1["role"] == "user"))
      assert to_string(user["content"]) =~ "Say hello"
    end

    test "tools nested under additional_tools arrive as real tool definitions" do
      # The whole point of flattening namespaces: unflattened, a Codex turn
      # reaches the model with no tools and the agent loop silently dies.
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, codex_body())

      assert {:ok, _conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())

      assert_receive {:openai_stub_hit, _scenario, %{body: body}}
      upstream = Jason.decode!(body)

      assert [%{"function" => %{"name" => "get_weather"}}] = upstream["tools"]
    end

    test "the synthetic Codex request body translates without raising" do
      base_url = OpenAIStubProvider.start(notify: self())

      parsed =
        @fixture
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("model", @model)
        |> Map.put("stream", false)

      assert {:ok, _conn, %Result{}} =
               Egress.ReqLLM.execute(egress_request(base_url, parsed), client_conn())

      assert_receive {:openai_stub_hit, _scenario, %{body: body}}
      upstream = Jason.decode!(body)

      # Nine tools across two namespaces, and the tool round trip at the tail
      # of that fixture must survive as a real assistant/tool exchange.
      assert length(upstream["tools"]) == 9
      assert Enum.any?(upstream["messages"], &(&1["role"] == "tool"))
    end
  end

  describe "non-streamed response" do
    test "the client gets a Responses-shaped body, not a chat completion" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, codex_body())

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())

      body = Jason.decode!(conn.resp_body)

      assert body["object"] == "response"
      assert body["status"] == "completed"
      assert String.starts_with?(body["id"], "resp_")
      refute Map.has_key?(body, "choices")

      assert [%{"type" => "message", "role" => "assistant", "content" => content}] =
               body["output"]

      assert [%{"type" => "output_text", "text" => "Hello"}] = content
    end

    test "a turn cut off by max_tokens reports status incomplete, not completed" do
      # Dialyzer caught this one: the status test originally also compared
      # against `:max_tokens` and the string spellings, none of which
      # `ReqLLM.Response.finish_reason/1` can return, so a truncated turn was
      # reported to the client as a clean completion.
      base_url = OpenAIStubProvider.start(always: "json-length")
      request = egress_request(base_url, codex_body())

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())

      assert Jason.decode!(conn.resp_body)["status"] == "incomplete"
    end

    test "usage comes back in Responses vocabulary with cache included in input" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, codex_body())

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())

      usage = Jason.decode!(conn.resp_body)["usage"]

      # The stub reports prompt_tokens 100 with 60 cached. Responses, like
      # Chat Completions and unlike Anthropic, reports input INCLUDING the
      # cached read — so 100, not 40.
      assert usage["input_tokens"] == 100
      assert usage["input_tokens_details"]["cached_tokens"] == 60
      assert usage["output_tokens"] == 9
      assert usage["total_tokens"] == 109
    end
  end

  describe "streamed response" do
    test "synthesizes the event sequence Codex needs to render anything" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, codex_body(%{"stream" => true}))

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())

      assert conn.state == :chunked
      assert conn.status == 200

      events = SSE.parse_json(conn.resp_body)
      types = Enum.map(events, & &1.event)

      assert List.first(types) == "response.created"
      assert List.last(types) == "response.completed"

      # Without content_part.added before the first delta Codex renders an
      # empty turn over a well-formed 200.
      assert Enum.find_index(types, &(&1 == "response.content_part.added")) <
               Enum.find_index(types, &(&1 == "response.output_text.delta"))

      text =
        for %{event: "response.output_text.delta", json: %{"delta" => delta}} <- events,
            into: "",
            do: delta

      assert text == "Hello"

      # No OpenAI sentinel on this wire — a client waiting for one would hang.
      refute conn.resp_body =~ "[DONE]"
    end

    test "the terminal frame carries usage the observation plane can settle" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, codex_body(%{"stream" => true}))

      assert {:ok, conn, %Result{usage: usage}} = Egress.ReqLLM.execute(request, client_conn())

      completed = conn.resp_body |> SSE.parse_json() |> List.last()

      assert completed.event == "response.completed"
      assert completed.json["response"]["usage"]["input_tokens"] == 100

      # `Result.usage` is the normalized settlement shape, where input
      # EXCLUDES the cache read — the inverse of what the client just saw on
      # the wire. Both describe the same 100 tokens; this is the rule that
      # keeps the ledger from double-counting them.
      assert usage["input_tokens"] == 40
      assert usage["cache_read_tokens"] == 60
      assert usage["input_includes_cached"] == false
    end

    test "sequence_number stays dense across a real translated stream" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, codex_body(%{"stream" => true}))

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())

      numbers =
        conn.resp_body
        |> SSE.parse_json()
        |> Enum.map(& &1.json["sequence_number"])

      assert numbers == Enum.to_list(0..(length(numbers) - 1))
    end
  end

  describe "errors" do
    test "an upstream failure reaches the client in the OpenAI envelope" do
      base_url = OpenAIStubProvider.start(always: "error-401")
      request = egress_request(base_url, codex_body())

      assert {:upstream_error, _conn, %Result{body: body, http_status: status}} =
               Egress.ReqLLM.execute(request, client_conn())

      assert status == 401

      decoded = Jason.decode!(body)
      # Responses shares OpenAI's envelope. An Anthropic-shaped body here
      # would parse as garbage in Codex and lose the real cause.
      assert %{"error" => %{"message" => _, "type" => _, "param" => nil}} = decoded
      refute Map.has_key?(decoded, "type")
    end
  end
end
