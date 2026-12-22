defmodule IxwayWeb.Plugs.GatewayNvidiaTest do
  @moduledoc """
  NVIDIA logical-provider qualification through real local HTTP/SSE. Every
  translated test enters as Anthropic or Responses; Chat enters the raw path.
  These synthetic counts and reasoning fields are fixture evidence only.
  """
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Dialect.SSE
  alias Ixway.Egress.TranslatedReasoning
  alias Ixway.Gateway.{InFlight, Keys, Registry}
  alias Ixway.NvidiaStubProvider
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @model "nvidia/llama-3.3-nemotron-super-49b-v1"
  @qualified "nvidia:" <> @model
  @credential "fixture-nvidia-endpoints-key-0123456789"
  @schema %{
    "type" => "object",
    "properties" => %{"country" => %{"type" => "string"}},
    "required" => ["country"]
  }

  setup context do
    on_exit(fn -> Observe.sync() end)
    original = Application.get_env(:ixway, Ixway.Gateway)
    id = "nvidia-fixture-#{System.unique_integer([:positive])}"

    url =
      NvidiaStubProvider.start(
        notify: self(),
        scenario: context[:scenario] || :answer,
        paced: context[:paced]
      )

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: id,
          provider: :nvidia,
          dialect: :openai_chat,
          engine: :cloud,
          base_url: url,
          auth: {:bearer, @credential},
          models: [@model]
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: id})
    Keys.warm_cache()
    %{token: token, backend_id: id}
  end

  for dialect <- [:openai_chat, :anthropic, :responses], stream <- [false, true] do
    test "#{dialect} #{if stream, do: "streamed", else: "buffered"} keeps reasoning, usage, identity and slash model",
         %{token: token, backend_id: id} do
      dialect = unquote(dialect)
      stream = unquote(stream)
      {conn, session} = post(token, dialect, body(dialect, stream))
      assert conn.status == 200
      assert_answer(conn, dialect, stream)
      assert_upstream()
      row = settled(session)
      assert row.backend_id == id
      assert row.requested_model == @qualified
      assert row.resolved_model == @model

      assert row.egress_path ==
               unquote(if(dialect == :openai_chat, do: "passthrough", else: "req_llm"))

      assert row.status == "ok"
      refute row.interrupted
      assert row.usage["input_tokens"] == 100
      assert row.usage["output_tokens"] == 9
      assert hd(row.routing_decision["candidate_states"])["provider"] == "nvidia"
    end

    @tag scenario: :tools
    test "#{dialect} #{if stream, do: "incremental", else: "buffered"} tool call replays into the following request",
         %{token: token} do
      dialect = unquote(dialect)
      stream = unquote(stream)
      first_body = body(dialect, stream)
      {first, first_session} = post(token, dialect, first_body)
      assert first.status == 200
      call = assert_tool(first, dialect, stream)
      upstream = assert_upstream()

      assert [
               %{
                 "type" => "function",
                 "function" => %{"name" => "lookup_capital", "parameters" => @schema}
               }
             ] = upstream["tools"]

      assert settled(first_session).status == "ok"

      {second, _session} = post(token, dialect, replay(first_body, dialect, call))
      assert second.status == 200
      assert_answer(second, dialect, stream)
      upstream = assert_upstream()

      assert Enum.any?(
               upstream["messages"],
               &match?(
                 %{"role" => "tool", "tool_call_id" => "call_capital", "content" => "Paris"},
                 &1
               )
             )

      assistant = Enum.find(upstream["messages"], &(&1["role"] == "assistant"))

      assert [
               %{
                 "id" => "call_capital",
                 "function" => %{"name" => "lookup_capital", "arguments" => arguments}
               }
             ] = assistant["tool_calls"]

      assert Jason.decode!(arguments) == %{"country" => "France"}
    end
  end

  for dialect <- [:anthropic, :responses], stream <- [false, true] do
    @tag scenario: :tools
    test "#{dialect} #{if stream, do: "streamed", else: "buffered"} named tool choice reaches NVIDIA as an OpenAI function choice",
         %{token: token} do
      dialect = unquote(dialect)
      stream = unquote(stream)
      request = body(dialect, stream) |> Map.put("tool_choice", named_choice(dialect))
      {conn, session} = post(token, dialect, request)
      assert conn.status == 200
      assert_tool(conn, dialect, stream)
      upstream = assert_upstream()

      assert upstream["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "lookup_capital"}
             }

      assert settled(session).egress_path == "req_llm"
    end
  end

  defp named_choice(:anthropic), do: %{"type" => "tool", "name" => "lookup_capital"}
  defp named_choice(:responses), do: %{"type" => "function", "name" => "lookup_capital"}

  for dialect <- [:openai_chat, :anthropic, :responses] do
    @tag scenario: {:error, 429, "rate_limit_exceeded"}
    test "#{dialect} fails over only to the second declared NVIDIA target", %{
      token: token,
      backend_id: id
    } do
      second_id = id <> "-second"
      second_url = NvidiaStubProvider.start(notify: self(), scenario: :answer)
      config = Application.fetch_env!(:ixway, Ixway.Gateway)
      [first] = config[:backends]
      second = %{first | id: second_id, base_url: second_url}
      alias_name = "nvidia-only-" <> id

      config =
        config
        |> Keyword.put(:backends, [first, second])
        |> Keyword.put(:aliases, [
          %{
            name: alias_name,
            targets: [%{backend: id, model: @model}, %{backend: second_id, model: @model}]
          }
        ])

      Application.put_env(:ixway, Ixway.Gateway, config)
      Registry.reload()
      request = body(unquote(dialect), false) |> Map.put("model", alias_name)
      {conn, session} = post(token, unquote(dialect), request)
      assert conn.status == 200
      assert_upstream()
      assert_upstream()
      refute_received {:nvidia_hit, _}
      row = settled(session)
      assert row.backend_id == second_id
      assert row.status == "ok"
      assert length(row.routing_decision["attempts"]) == 2
      assert hd(row.routing_decision["attempts"])["outcome"]["http_status"] == 429
      assert Registry.cooled_down?(id)
    end

    @tag scenario: :length
    test "#{dialect} preserves the output-limit finish reason", %{token: token} do
      dialect = unquote(dialect)
      {conn, session} = post(token, dialect, body(dialect, false))
      assert conn.status == 200
      decoded = Jason.decode!(conn.resp_body)

      assert_output_limit(decoded, dialect)

      assert settled(session).usage["output_tokens"] == 9
    end

    @tag scenario: :interrupted
    test "#{dialect} cut stream retains interruption and unknown usage", %{token: token} do
      dialect = unquote(dialect)
      {conn, session} = post(token, dialect, body(dialect, true))
      assert conn.status == 200
      assert conn.resp_body =~ "Par"
      row = settled(session)
      assert row.interrupted
      assert row.usage == nil or row.usage["usage_complete"] == false
      assert is_nil(get_in(row.usage || %{}, ["input_tokens"]))
      assert is_nil(get_in(row.usage || %{}, ["output_tokens"]))
      assert_upstream()
      refute_received {:nvidia_hit, _}
    end

    @tag paced: true
    test "#{dialect} cancellation releases the serving lease", %{token: token, backend_id: id} do
      {_, session} = post(token, unquote(dialect), body(unquote(dialect), true), 1)
      row = settled(session)
      assert row.status == "client_cancelled"
      assert row.interrupted
      assert InFlight.depth(id) == 0
    end

    @tag scenario: {:error, 429, "rate_limit_exceeded"}
    test "#{dialect} streamed request retains pre-content 429 and Retry-After", %{token: token} do
      {conn, session} = post(token, unquote(dialect), body(unquote(dialect), true))
      assert conn.status == 429
      assert get_resp_header(conn, "retry-after") == ["7"]
      assert_upstream()
      refute_received {:nvidia_hit, _}
      assert settled(session).status == "upstream_error"
    end

    for {status, code} <- [
          {401, "invalid_api_key"},
          {403, "quota_exceeded"},
          {429, "rate_limit_exceeded"},
          {500, "server_error"},
          {503, "unavailable"}
        ] do
      @tag scenario: {:error, status, code}
      test "#{dialect} upstream #{status} #{code} does not secretly retry", %{
        token: token,
        backend_id: id
      } do
        {conn, session} = post(token, unquote(dialect), body(unquote(dialect), false))

        assert conn.status ==
                 if(unquote(dialect) == :anthropic and unquote(status) == 503,
                   do: 529,
                   else: unquote(status)
                 )

        assert conn.resp_body =~ unquote(code)
        assert_upstream()
        refute_received {:nvidia_hit, _}
        row = settled(session)
        assert row.status == "upstream_error"
        assert row.usage == nil

        if unquote(status) == 429 do
          assert get_resp_header(conn, "retry-after") == ["7"]
          refute Registry.cooled_down?(id)
        end
      end
    end
  end

  test "ordinary scoped keys discover and use only their NVIDIA demo profile", %{backend_id: id} do
    work = "ixway/demo-nvidia-work"
    analysis = "ixway/demo-nvidia-analysis"
    config = Application.fetch_env!(:ixway, Ixway.Gateway)

    config =
      config
      |> Keyword.put(
        :intents,
        Enum.map(
          [work, analysis],
          &%{name: &1, capability: :standard, targets: [%{backend: id, model: @model}]}
        )
      )
      |> Keyword.put(:declared_capabilities, [
        %{
          backend: id,
          model: @model,
          class: :standard,
          capabilities: [:completion, :tools, :thinking]
        }
      ])

    Application.put_env(:ixway, Ixway.Gateway, config)
    Registry.reload()

    for {profile, forbidden} <- [{work, analysis}, {analysis, work}] do
      {:ok, _key, token} = Keys.create_key(%{name: id <> profile, allowed_intents: [profile]})
      Keys.warm_cache()

      models =
        conn(:get, "/v1/models")
        |> put_req_header("authorization", "Bearer " <> token)
        |> Gateway.call([])

      assert Enum.map(Jason.decode!(models.resp_body)["data"], & &1["id"]) == [profile]
      request = body(:openai_chat, false) |> Map.put("model", profile)
      {response, session} = post(token, :openai_chat, request)
      assert response.status == 200
      assert_upstream()
      row = settled(session)
      assert row.backend_id == id
      assert row.requested_model == profile
      assert row.resolved_model == @model
      assert row.routing_decision["resolved_via"] == "intent"
      assert {%{status: 403}, _} = post(token, :openai_chat, body(:openai_chat, false))
      assert {%{status: 403}, _} = post(token, :openai_chat, Map.put(request, "model", forbidden))
      refute_received {:nvidia_hit, _}
    end
  end

  defp assert_output_limit(decoded, :openai_chat),
    do: assert(hd(decoded["choices"])["finish_reason"] == "length")

  defp assert_output_limit(decoded, :anthropic),
    do: assert(decoded["stop_reason"] == "max_tokens")

  defp assert_output_limit(decoded, :responses), do: assert(decoded["status"] == "incomplete")

  defp post(token, dialect, body, close_after \\ nil) do
    session = "nvidia-session-#{System.unique_integer([:positive])}"

    conn =
      conn(:post, path(dialect), Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-ixway-session-id", session)

    conn = if close_after, do: Ixway.ClosingAdapter.wrap(conn, close_after), else: conn
    {Gateway.call(conn, []), session}
  end

  defp path(:openai_chat), do: "/v1/chat/completions"
  defp path(:anthropic), do: "/v1/messages"
  defp path(:responses), do: "/v1/responses"

  defp body(dialect, stream) do
    common = %{"model" => @qualified, "stream" => stream, "max_tokens" => 64}

    extra =
      case dialect do
        :openai_chat ->
          %{
            "messages" => [%{"role" => "user", "content" => "Capital of France?"}],
            "tools" => [
              %{
                "type" => "function",
                "function" => %{
                  "name" => "lookup_capital",
                  "description" => "Find a capital",
                  "parameters" => @schema
                }
              }
            ]
          }

        :anthropic ->
          %{
            "messages" => [%{"role" => "user", "content" => "Capital of France?"}],
            "thinking" => %{"type" => "adaptive"},
            "tools" => [
              %{
                "name" => "lookup_capital",
                "description" => "Find a capital",
                "input_schema" => @schema
              }
            ]
          }

        :responses ->
          %{
            "input" => [
              %{"type" => "message", "role" => "user", "content" => "Capital of France?"}
            ],
            "reasoning" => %{"summary" => "auto"},
            "tools" => [
              %{
                "type" => "function",
                "name" => "lookup_capital",
                "description" => "Find a capital",
                "parameters" => @schema
              }
            ]
          }
      end

    Map.merge(common, extra)
  end

  defp assert_upstream do
    assert_receive {:nvidia_hit, hit}
    assert hit.path == "/v1/chat/completions"
    assert {"authorization", "Bearer " <> @credential} in hit.headers
    refute List.keymember?(hit.headers, "x-api-key", 0)
    assert hit.body["model"] == @model
    hit.body
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp assert_answer(conn, dialect, false) do
    decoded = Jason.decode!(conn.resp_body)

    case dialect do
      :openai_chat ->
        assert hd(decoded["choices"])["message"]["content"] == "Paris"
        assert hd(decoded["choices"])["message"]["reasoning_content"] == "Check the capital."
        assert hd(decoded["choices"])["finish_reason"] == "stop"

      :anthropic ->
        assert [
                 %{
                   "type" => "thinking",
                   "thinking" => "Check the capital.",
                   "signature" => marker
                 },
                 %{"type" => "text", "text" => "Paris"}
               ] = decoded["content"]

        assert marker == TranslatedReasoning.marker()
        assert decoded["stop_reason"] == "end_turn"

      :responses ->
        assert [
                 %{"type" => "reasoning", "summary" => [%{"text" => "Check the capital."}]},
                 %{"type" => "message", "content" => [%{"text" => "Paris"}]}
               ] = decoded["output"]

        assert decoded["status"] == "completed"
    end
  end

  defp assert_answer(conn, :openai_chat, true) do
    events = SSE.parse_json(conn.resp_body)
    deltas = for %{json: %{"choices" => [%{"delta" => delta}]}} <- events, do: delta
    assert Enum.map_join(deltas, &(&1["content"] || "")) == "Paris"
    assert Enum.map_join(deltas, &(&1["reasoning_content"] || "")) == "Check the capital."
    assert conn.resp_body =~ "data: [DONE]"
  end

  defp assert_answer(conn, :anthropic, true) do
    events = SSE.parse_json(conn.resp_body)

    assert for(
             %{json: %{"delta" => %{"type" => "text_delta", "text" => text}}} <- events,
             into: "",
             do: text
           ) == "Paris"

    assert for(
             %{json: %{"delta" => %{"type" => "thinking_delta", "thinking" => text}}} <- events,
             into: "",
             do: text
           ) == "Check the capital."

    assert List.last(events).event == "message_stop"
  end

  defp assert_answer(conn, :responses, true) do
    events = SSE.parse_json(conn.resp_body)

    assert for(
             %{event: "response.output_text.delta", json: %{"delta" => text}} <- events,
             into: "",
             do: text
           ) == "Paris"

    assert for(
             %{event: "response.reasoning_summary_text.delta", json: %{"delta" => text}} <- events,
             into: "",
             do: text
           ) == "Check the capital."

    assert Enum.any?(events, &(&1.event == "response.completed"))
  end

  defp assert_tool(conn, dialect, false) do
    decoded = Jason.decode!(conn.resp_body)

    call =
      case dialect do
        :openai_chat ->
          assert hd(decoded["choices"])["finish_reason"] == "tool_calls"
          hd(hd(decoded["choices"])["message"]["tool_calls"])

        :anthropic ->
          assert decoded["stop_reason"] == "tool_use"
          hd(decoded["content"])

        :responses ->
          hd(decoded["output"])
      end

    validate_call(call, dialect)
    call
  end

  defp assert_tool(conn, dialect, true) do
    events = SSE.parse_json(conn.resp_body)

    call =
      case dialect do
        :openai_chat ->
          pieces =
            for %{json: %{"choices" => [%{"delta" => %{"tool_calls" => [call]}}]}} <- events,
                do: call

          assert length(pieces) == 3
          first = hd(pieces)
          assert first["index"] == 0
          args = Enum.map_join(pieces, &get_in(&1, ["function", "arguments"]))
          put_in(first, ["function", "arguments"], args)

        :anthropic ->
          start =
            Enum.find(events, &match?(%{json: %{"content_block" => %{"type" => "tool_use"}}}, &1)).json[
              "content_block"
            ]

          args =
            for %{json: %{"delta" => %{"partial_json" => part}}} <- events, into: "", do: part

          assert length(for %{json: %{"delta" => %{"partial_json" => _}}} <- events, do: :part) >=
                   2

          assert Enum.any?(
                   events,
                   &match?(%{json: %{"delta" => %{"stop_reason" => "tool_use"}}}, &1)
                 )

          Map.put(start, "input", Jason.decode!(args))

        :responses ->
          deltas =
            for %{event: "response.function_call_arguments.delta", json: json} <- events,
                do: json["delta"]

          assert length(deltas) >= 2
          response = Enum.find(events, &(&1.event == "response.completed")).json["response"]
          call = hd(response["output"])
          assert call["arguments"] == Enum.join(deltas)
          call
      end

    validate_call(call, dialect)
    call
  end

  defp validate_call(call, :openai_chat) do
    assert call["id"] == "call_capital"
    assert call["function"]["name"] == "lookup_capital"
    assert Jason.decode!(call["function"]["arguments"]) == %{"country" => "France"}
  end

  defp validate_call(call, :anthropic) do
    assert call["id"] == "call_capital"
    assert call["name"] == "lookup_capital"
    assert call["input"] == %{"country" => "France"}
  end

  defp validate_call(call, :responses) do
    assert call["call_id"] == "call_capital"
    assert call["name"] == "lookup_capital"
    assert Jason.decode!(call["arguments"]) == %{"country" => "France"}
  end

  defp replay(body, :openai_chat, call),
    do:
      Map.update!(
        body,
        "messages",
        &(&1 ++
            [
              %{
                "role" => "assistant",
                "content" => nil,
                "tool_calls" => [Map.delete(call, "index")]
              },
              %{"role" => "tool", "tool_call_id" => "call_capital", "content" => "Paris"}
            ])
      )

  defp replay(body, :anthropic, call),
    do:
      Map.update!(
        body,
        "messages",
        &(&1 ++
            [
              %{"role" => "assistant", "content" => [call]},
              %{
                "role" => "user",
                "content" => [
                  %{
                    "type" => "tool_result",
                    "tool_use_id" => "call_capital",
                    "content" => "Paris"
                  }
                ]
              }
            ])
      )

  defp replay(body, :responses, call),
    do:
      Map.update!(
        body,
        "input",
        &(&1 ++
            [
              call,
              %{
                "type" => "function_call_output",
                "call_id" => "call_capital",
                "output" => "Paris"
              }
            ])
      )
end
