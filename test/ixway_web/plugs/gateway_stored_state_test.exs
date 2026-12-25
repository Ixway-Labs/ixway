defmodule IxwayWeb.Plugs.GatewayStoredStateTest do
  @moduledoc """
  A Responses request that continues context the provider stored
  (`previous_response_id`, `conversation`, an `item_reference` input item)
  reaches only a backend that speaks Responses natively. Translated, it would
  arrive as its new turn alone and answer 200 with the context silently gone,
  so a translated candidate is skipped; when every candidate is skipped the
  client is told to send the full history.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{InFlight, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @key_env "IXWAY_TEST_STORED_STATE_GEMINI_KEY"
  @limit "no native Responses backend serves this model; send the full history in input"
  @untyped "An input item with an id and no type or role is read as an item_reference"

  @markers %{
    "previous_response_id" => %{"previous_response_id" => "resp_parent"},
    "conversation" => %{"conversation" => "conv_parent"},
    "item_reference" => %{
      "input" => [
        %{"type" => "item_reference", "id" => "msg_parent"},
        %{"role" => "user", "content" => "And then?"}
      ]
    },
    "item_reference without a type" => %{
      "input" => [
        %{"id" => "msg_parent"},
        %{"role" => "user", "content" => "And then?"}
      ]
    },
    "item_reference with a null type" => %{
      "input" => [
        %{"type" => nil, "id" => "msg_parent"},
        %{"role" => "user", "content" => "And then?"}
      ]
    }
  }

  setup do
    owner = self()

    upstream = fn conn, _opts ->
      {:ok, body, conn} = read_body(conn)
      auth = conn |> get_req_header("authorization") |> List.first()
      send(owner, {:upstream, conn.request_path, auth, body})
      respond(conn, auth, body)
    end

    server = start_supervised!({Bandit, plug: upstream, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"

    original = Application.get_env(:ixway, Ixway.Gateway)
    previous_key = System.get_env(@key_env)
    System.put_env(@key_env, "synthetic-gemini-key")

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "chat",
          dialect: :openai_chat,
          engine: :vllm,
          base_url: url,
          auth: :none,
          models: ["llama-fixture", "mixed-fixture", "chat-first-fixture", "busy-fixture"],
          priority: 20
        },
        %{
          id: "claude",
          provider: :anthropic,
          dialect: :anthropic,
          engine: :cloud,
          base_url: url,
          auth: {:bearer, "synthetic-anthropic"},
          models: ["claude-fixture"]
        },
        %{
          id: "gemini",
          provider: :google,
          engine: :cloud,
          base_url: url,
          auth: {:google_api_key, {:env, @key_env}},
          models: ["gemini-fixture"]
        },
        %{
          id: "native",
          provider: :openai,
          dialect: :responses,
          base_url: url,
          auth: {:bearer, "native-key"},
          models: ["gpt-fixture", "chat-first-fixture"],
          priority: 30
        },
        %{
          id: "native-busy",
          provider: :openai,
          dialect: :responses,
          base_url: url,
          auth: {:bearer, "native-key"},
          models: ["busy-fixture"],
          max_parallel: 1,
          priority: 10
        },
        %{
          id: "native-limited",
          provider: :openai,
          dialect: :responses,
          base_url: url,
          auth: {:bearer, "limited-key"},
          models: ["mixed-fixture"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()

      if previous_key,
        do: System.put_env(@key_env, previous_key),
        else: System.delete_env(@key_env)
    end)

    {:ok, _, token} =
      Keys.create_key(%{name: "stored-state-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()
    %{token: token}
  end

  for {marker, _} <- @markers, model <- ["llama-fixture", "claude-fixture", "gemini-fixture"] do
    @tag :regression
    test "#{marker} is refused, not translated, for #{model}", %{token: token} do
      reply = post(token, continuation(unquote(model), unquote(marker)))

      assert reply.status == 404
      error = Jason.decode!(reply.resp_body)["error"]
      assert error["type"] == "not_found_error" or error["code"] == "not_found_error"
      assert error["message"] =~ @limit
      assert error["message"] =~ @untyped
      refute_received {:upstream, _, _, _}

      assert [%{"outcome" => %{"reason" => "stored_state_requires_responses"}}] =
               routing_decision(reply)["attempts"]

      refute Registry.cooled_down?(backend_for(unquote(model)))
    end
  end

  for {marker, _} <- @markers do
    test "#{marker} reaches a native Responses backend byte for byte", %{token: token} do
      body = Jason.encode!(continuation("gpt-fixture", unquote(marker)))
      reply = post_raw(token, body)

      assert reply.status == 200
      assert_receive {:upstream, "/v1/responses", "Bearer native-key", ^body}
    end
  end

  test "a native holder's failure does not fall through to a translated backend",
       %{token: token} do
    reply = post(token, continuation("mixed-fixture", "previous_response_id"))

    # The provider's own 429 reaches the client, not a translated 200.
    assert reply.status == 429
    assert_receive {:upstream, "/v1/responses", "Bearer limited-key", _}
    refute_received {:upstream, "/v1/chat/completions", _, _}

    # The translated candidate was passed over before the loop and the
    # native one answered, so the trace holds only the native try.
    assert [
             %{
               "outcome" => %{"http_status" => 429},
               "target" => %{"backend" => "native-limited"}
             }
           ] = routing_decision(reply)["attempts"]

    refute Registry.cooled_down?("chat")
  end

  test "a busy native backend is not diverted to a candidate that would be skipped",
       %{token: token} do
    # Stand in for a request already holding the native backend's one slot.
    # With a translated candidate behind it, diversion would pass the native
    # one over, the translated one would be skipped, and the client would be
    # told no native backend exists. With nowhere servable to go, it queues.
    held = InFlight.checkout("native-busy")

    try do
      reply = post(token, continuation("busy-fixture", "previous_response_id"))

      assert reply.status == 200
      assert_receive {:upstream, "/v1/responses", "Bearer native-key", _}
      refute_received {:upstream, "/v1/chat/completions", _, _}

      # Served by its first servable candidate: one attempt, not a failover.
      assert [%{"outcome" => %{"kind" => "relayed"}, "target" => %{"backend" => "native-busy"}}] =
               routing_decision(reply)["attempts"]
    after
      InFlight.checkin(held)
    end
  end

  test "a translated candidate ahead of a native one is passed over", %{token: token} do
    reply = post(token, continuation("chat-first-fixture", "item_reference"))

    assert reply.status == 200
    assert_receive {:upstream, "/v1/responses", "Bearer native-key", _}
    refute_received {:upstream, "/v1/chat/completions", _, _}

    # Served by its first servable candidate: one attempt, not a failover.
    assert [%{"outcome" => %{"kind" => "relayed"}, "target" => %{"backend" => "native"}}] =
             routing_decision(reply)["attempts"]
  end

  test "a request without stored state still translates, and says nothing was stored",
       %{token: token} do
    body = %{
      "model" => "llama-fixture",
      "store" => true,
      "previous_response_id" => nil,
      "input" => [%{"role" => "user", "content" => "Hello"}]
    }

    reply = post(token, body)
    assert reply.status == 200
    assert_receive {:upstream, "/v1/chat/completions", _, _}
    response = Jason.decode!(reply.resp_body)
    assert "resp_ixway_" <> _ = response["id"]
    assert response["store"] == false

    streamed = post(token, Map.put(body, "stream", true))
    assert streamed.status == 200
    assert streamed.resp_body =~ ~s("store":false)
    refute streamed.resp_body =~ ~s("store":true)
  end

  @null_typed [
    %{"type" => nil, "role" => "developer", "content" => "Be brief."},
    %{"type" => nil, "role" => "user", "content" => "Is 391 prime?"},
    %{"type" => nil, "id" => "msg_1", "role" => "assistant", "content" => "No."},
    %{"type" => nil, "role" => "user", "content" => "And 397?"}
  ]

  test "messages with a null type reach a native Responses backend byte for byte",
       %{token: token} do
    body = Jason.encode!(%{"model" => "gpt-fixture", "input" => @null_typed})

    assert post_raw(token, body).status == 200
    assert_receive {:upstream, "/v1/responses", "Bearer native-key", ^body}
  end

  test "messages with a null type are translated, developer text included", %{token: token} do
    assert post(token, %{"model" => "llama-fixture", "input" => @null_typed}).status == 200
    assert_receive {:upstream, "/v1/chat/completions", _, sent}

    messages = Jason.decode!(sent)["messages"]
    assert Enum.map(messages, & &1["role"]) == ~w(system user assistant user)
    assert sent =~ "Be brief."
    assert sent =~ "And 397?"
  end

  for {field, value} <- [
        {"previous_response_id", "resp_ixway_6f2b1c1e-0000-4000-8000-000000000000"},
        {"input", [%{"type" => "item_reference", "id" => "msg_ixway_6f2b_0"}]},
        {"input", [%{"type" => "item_reference", "id" => "fc_ixway_1"}]},
        {"input", [%{"id" => "msg_ixway_6f2b_0"}]},
        {"input", [%{"type" => nil, "id" => "rs_ixway_1"}]}
      ] do
    test "an id Ixway minted on a translated route is refused (#{inspect(value)})",
         %{token: token} do
      body =
        Map.put(
          %{"model" => "gpt-fixture", "input" => [%{"role" => "user", "content" => "Go on"}]},
          unquote(field),
          unquote(Macro.escape(value))
        )

      reply = post(token, body)

      assert reply.status == 400
      message = Jason.decode!(reply.resp_body)["error"]["message"]
      assert message =~ "Ixway translated from another provider's API"
      assert message =~ "Send the full history in input"
      assert message =~ @untyped
      refute_received {:upstream, _, _, _}
    end
  end

  test "full history whose items keep the ids Ixway minted still translates", %{token: token} do
    history = [
      %{"role" => "user", "content" => "Hello"},
      %{"id" => "msg_ixway_1", "role" => "assistant", "content" => "Hello."},
      %{
        "type" => "message",
        "id" => "msg_ixway_2",
        "role" => "assistant",
        "content" => [%{"type" => "output_text", "text" => "Still here."}]
      },
      %{
        "type" => "function_call",
        "id" => "fc_ixway_1",
        "call_id" => "call_1",
        "name" => "read",
        "arguments" => "{}"
      },
      %{"type" => "function_call_output", "call_id" => "call_1", "output" => "ok"},
      %{"role" => "user", "content" => "And then?"}
    ]

    reply = post(token, %{"model" => "llama-fixture", "input" => history})

    assert reply.status == 200
    assert_receive {:upstream, "/v1/chat/completions", _, body}
    assert body =~ "Still here."
  end

  defp continuation(model, marker) do
    Map.merge(
      %{
        "model" => model,
        "store" => true,
        "input" => [%{"role" => "user", "content" => "And then?"}]
      },
      @markers[marker]
    )
  end

  defp backend_for("llama-fixture"), do: "chat"
  defp backend_for("claude-fixture"), do: "claude"
  defp backend_for("gemini-fixture"), do: "gemini"

  defp respond(%{request_path: "/v1/responses"} = conn, "Bearer limited-key", _body),
    do: json(conn, 429, %{"error" => %{"message" => "Rate limit reached", "type" => "requests"}})

  defp respond(%{request_path: "/v1/responses"} = conn, _auth, _body) do
    json(conn, 200, %{
      "id" => "resp_child",
      "object" => "response",
      "status" => "completed",
      "model" => "gpt-fixture",
      "output" => [],
      "usage" => %{"input_tokens" => 10, "output_tokens" => 1, "total_tokens" => 11}
    })
  end

  defp respond(%{request_path: "/v1/chat/completions"} = conn, _auth, body) do
    if Jason.decode!(body)["stream"] == true,
      do: stream_chat(conn),
      else: chat_json(conn)
  end

  defp respond(conn, _auth, _body), do: send_resp(conn, 500, "unexpected upstream path")

  defp stream_chat(conn) do
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

    for event <- [
          %{
            "choices" => [
              %{"index" => 0, "delta" => %{"role" => "assistant", "content" => "Hello."}}
            ]
          },
          %{"choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}]}
        ] do
      chunk(
        conn,
        "data: " <>
          Jason.encode!(
            Map.merge(
              %{"id" => "c1", "object" => "chat.completion.chunk", "model" => "llama-fixture"},
              event
            )
          ) <> "\n\n"
      )
    end

    {:ok, conn} = chunk(conn, "data: [DONE]\n\n")
    conn
  end

  defp chat_json(conn) do
    json(conn, 200, %{
      "id" => "chatcmpl-1",
      "object" => "chat.completion",
      "created" => 1,
      "model" => "llama-fixture",
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => "stop",
          "message" => %{"role" => "assistant", "content" => "Hello."}
        }
      ],
      "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 2, "total_tokens" => 7}
    })
  end

  defp json(conn, status, map),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(map))

  defp post(token, body), do: post_raw(token, Jason.encode!(body))

  defp post_raw(token, body) do
    conn(:post, "/v1/responses", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-ixway-key", token)
    |> Gateway.call([])
  end

  defp routing_decision(reply) do
    Observe.sync()
    [request_id] = get_resp_header(reply, "x-ixway-request-id")
    Repo.get!(RequestRecord, request_id).routing_decision
  end
end
