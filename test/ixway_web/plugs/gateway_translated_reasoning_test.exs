defmodule IxwayWeb.Plugs.GatewayTranslatedReasoningTest do
  @moduledoc """
  A translated upstream's reasoning reaches a client that asked to see it, in
  that client's own reasoning container (ADR-0197).

  Before, every reasoning delta was dropped: an Anthropic client with
  thinking on, behind an OpenAI-shaped reasoning model, got the answer and
  never the thought — and, until keepalives, nothing at all while the model
  thought. The marker a translated block carries in place of a provider
  signature must then never reach a provider: the last tests replay one to a
  native backend.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Dialect.SSE
  alias Ixway.Egress.TranslatedReasoning
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.{CaptureBody, RawCapture, RequestRecord}
  alias Ixway.OpenAIStubProvider
  alias IxwayWeb.Plugs.Gateway

  @marker TranslatedReasoning.marker()
  # The stub's eight `reasoning_content` deltas.
  @thought String.duplicate("thinking ", 8)

  setup do
    on_exit(fn -> Observe.sync() end)

    reasoning = OpenAIStubProvider.start(always: "stream-reasoning")
    reasoning_json = OpenAIStubProvider.start(always: "reasoning-json")
    native = StubProvider.start(notify: self())
    thinking = StubProvider.start(always: "thinking-stream")
    thinking_json = StubProvider.start(always: "thinking-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        translated("reasoning", reasoning, ["llama-reasoning"]),
        translated("reasoning-json", reasoning_json, ["llama-reasoning-json"]),
        %{
          id: "native",
          base_url: native,
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["claude-native"]
        },
        %{
          id: "thinking",
          base_url: thinking,
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["claude-thinking"]
        },
        %{
          id: "thinking-json",
          base_url: thinking_json,
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["claude-thinking-json"]
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "translated-reasoning-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()

    losses =
      :telemetry_test.attach_event_handlers(self(), [[:ixway, :egress, :translation_loss]])

    on_exit(fn -> :telemetry.detach(losses) end)
    %{token: token, losses: losses}
  end

  defp translated(id, url, models),
    do: %{
      id: id,
      dialect: :openai_chat,
      engine: :vllm,
      base_url: url,
      auth: :none,
      models: models
    }

  defp post(token, path, body) do
    session = "translated-reasoning-#{System.unique_integer([:positive])}"

    conn =
      conn(:post, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    {conn, session}
  end

  defp messages(model, extra) do
    Map.merge(
      %{
        "model" => model,
        "max_tokens" => 64,
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      },
      extra
    )
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp events(conn), do: SSE.parse_json(conn.resp_body)

  defp deltas(events, type, field) do
    for %{json: %{"delta" => %{"type" => ^type} = delta}} <- events, into: "", do: delta[field]
  end

  defp refute_reasoning_loss(ref) do
    refute_received {[:ixway, :egress, :translation_loss], ^ref, _, %{dropped: :reasoning}}
  end

  describe "an Anthropic client" do
    test "that turned thinking on gets a signed thinking block before the text", %{
      token: token,
      losses: losses
    } do
      thinking = %{"thinking" => %{"type" => "enabled", "budget_tokens" => 1024}}
      {conn, session} = post(token, "/v1/messages", messages("llama-reasoning", thinking))

      assert conn.status == 200
      events = events(conn)

      starts =
        for %{event: "content_block_start", json: json} <- events,
            do: {json["index"], json["content_block"]["type"]}

      assert starts == [{0, "thinking"}, {1, "text"}]
      assert deltas(events, "thinking_delta", "thinking") == @thought
      assert deltas(events, "signature_delta", "signature") == @marker
      assert deltas(events, "text_delta", "text") == "Hello"
      refute_reasoning_loss(losses)

      row = settled(session)
      assert row.status == "ok"
      assert row.usage["output_tokens"] == 9
    end

    test "that did not is sent no thinking, and the reasoning is a recorded loss", %{
      token: token,
      losses: losses
    } do
      {conn, _session} = post(token, "/v1/messages", messages("llama-reasoning", %{}))

      assert conn.status == 200
      refute conn.resp_body =~ "thinking"
      assert deltas(events(conn), "text_delta", "text") == "Hello"

      assert_received {[:ixway, :egress, :translation_loss], ^losses, %{count: 1},
                       %{dropped: :reasoning}}
    end

    test "gets the thinking block in a non-streamed answer too", %{token: token} do
      body =
        messages("llama-reasoning-json", %{
          "stream" => false,
          "thinking" => %{"type" => "adaptive"}
        })

      {conn, _session} = post(token, "/v1/messages", body)

      assert conn.status == 200

      assert [
               %{"type" => "thinking", "thinking" => "Let me think.", "signature" => @marker},
               %{"type" => "text", "text" => "Hello"}
             ] = Jason.decode!(conn.resp_body)["content"]
    end
  end

  # Behind an Anthropic backend, so the answer is translated — an OpenAI-shaped
  # backend would relay its own `reasoning_content` untouched.
  describe "an OpenAI Chat client" do
    test "gets reasoning_content deltas before the content", %{token: token, losses: losses} do
      {conn, session} = post(token, "/v1/chat/completions", messages("claude-thinking", %{}))

      assert conn.status == 200

      choices = for %{json: %{"choices" => [choice]}} <- events(conn), do: choice["delta"]
      reasoning = for %{"reasoning_content" => text} <- choices, into: "", do: text
      content = for %{"content" => text} when is_binary(text) <- choices, into: "", do: text

      assert reasoning == "Let me think."
      assert content == "Hello"
      # The provider's signature has no place on this wire, and is not sent.
      refute conn.resp_body =~ "EqQBCgIYAhIM"
      refute_reasoning_loss(losses)
      assert settled(session).status == "ok"
    end

    test "gets message.reasoning_content in a non-streamed answer", %{token: token} do
      body = messages("claude-thinking-json", %{"stream" => false})
      {conn, _session} = post(token, "/v1/chat/completions", body)

      assert conn.status == 200

      assert %{"reasoning_content" => "Let me think.", "content" => "Hello"} =
               hd(Jason.decode!(conn.resp_body)["choices"])["message"]
    end
  end

  describe "a Responses client" do
    defp responses(model, extra) do
      Map.merge(%{"model" => model, "stream" => true, "input" => "hello"}, extra)
    end

    test "that asked for a summary gets a reasoning item before the message", %{token: token} do
      body = responses("llama-reasoning", %{"reasoning" => %{"summary" => "auto"}})
      {conn, session} = post(token, "/v1/responses", body)

      assert conn.status == 200
      events = events(conn)

      assert for(
               %{event: "response.reasoning_summary_text.delta", json: json} <- events,
               into: "",
               do: json["delta"]
             ) == @thought

      completed = Enum.find(events, &(&1.event == "response.completed")).json["response"]
      assert [reasoning, message] = completed["output"]
      assert reasoning["type"] == "reasoning"
      assert reasoning["encrypted_content"] == @marker
      assert message["type"] == "message"
      assert settled(session).status == "ok"
    end

    test "gets the reasoning item in a non-streamed answer too", %{token: token} do
      body =
        responses("llama-reasoning-json", %{
          "stream" => false,
          "reasoning" => %{"summary" => "detailed"}
        })

      {conn, _session} = post(token, "/v1/responses", body)

      assert conn.status == 200

      assert [
               %{
                 "type" => "reasoning",
                 "summary" => [%{"type" => "summary_text", "text" => "Let me think."}],
                 "encrypted_content" => @marker
               },
               %{"type" => "message"}
             ] = Jason.decode!(conn.resp_body)["output"]
    end

    test "that did not gets the message alone", %{token: token} do
      body = responses("llama-reasoning", %{"reasoning" => %{"effort" => "low"}})
      {conn, _session} = post(token, "/v1/responses", body)

      refute conn.resp_body =~ "reasoning_summary"
      completed = Enum.find(events(conn), &(&1.event == "response.completed")).json["response"]
      assert Enum.map(completed["output"], & &1["type"]) == ["message"]
    end
  end

  describe "replayed to a native backend" do
    test "a translated thinking block is removed before the provider sees it", %{token: token} do
      # The first turn, translated: the client keeps the block it was sent.
      thinking = %{"thinking" => %{"type" => "enabled", "budget_tokens" => 1024}}
      {first, _session} = post(token, "/v1/messages", messages("llama-reasoning", thinking))
      events = events(first)

      replayed = %{
        "type" => "thinking",
        "thinking" => deltas(events, "thinking_delta", "thinking"),
        "signature" => deltas(events, "signature_delta", "signature")
      }

      # The next, relayed byte-for-byte to an Anthropic backend.
      history = [
        %{"role" => "user", "content" => "hello"},
        %{
          "role" => "assistant",
          "content" => [replayed, %{"type" => "text", "text" => "Hello"}]
        },
        %{"role" => "user", "content" => "and again"}
      ]

      body = messages("claude-native", Map.put(thinking, "messages", history))
      {conn, session} = post(token, "/v1/messages", body)

      assert conn.status == 200
      assert_received {:stub_hit, _scenario, %{body: forwarded}}

      assert Enum.at(Jason.decode!(forwarded)["messages"], 1)["content"] == [
               %{"type" => "text", "text" => "Hello"}
             ]

      # Identity is still the client's own body; the wire truth rides beside it.
      row = settled(session)
      assert row.status == "ok"

      capture = Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^row.id)
      assert CaptureBody.request_body(capture) == Jason.encode!(body)
      assert CaptureBody.forwarded_body(capture) == forwarded
    end

    test "a body without one is relayed as the client's own bytes", %{token: token} do
      history = [
        %{"role" => "user", "content" => "what is #{@marker}?"},
        %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "A marker."}]},
        %{"role" => "user", "content" => "thanks"}
      ]

      body = messages("claude-native", %{"messages" => history})
      {conn, _session} = post(token, "/v1/messages", body)

      assert conn.status == 200
      assert_received {:stub_hit, _scenario, %{body: forwarded}}
      assert forwarded == Jason.encode!(body)
    end
  end
end
