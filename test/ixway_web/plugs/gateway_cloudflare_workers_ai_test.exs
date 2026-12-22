defmodule IxwayWeb.Plugs.GatewayCloudflareWorkersAITest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @model "@cf/openai/gpt-oss-20b"
  @path "/client/v4/accounts/0123456789abcdef0123456789abcdef/ai/v1/chat/completions"

  setup context do
    owner = self()

    plug = fn conn, _ ->
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      send(owner, {:workers_ai, conn.request_path, conn.req_headers, body})

      cond do
        conn.request_path != @path ->
          send_resp(conn, 404, "wrong account path")

        context[:error] ->
          conn
          |> put_resp_header("retry-after", "7")
          |> put_resp_content_type("application/json")
          |> send_resp(context.error, ~s({"error":{"message":"refused","code":"refused"}}))

        true ->
          respond(conn, body, context)
      end
    end

    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "workers-ai-wire",
          provider: :cloudflare_workers_ai,
          dialect: :openai_chat,
          engine: :cloud,
          base_url:
            "http://127.0.0.1:#{port}" <> String.trim_trailing(@path, "/chat/completions"),
          auth: {:bearer, "synthetic-cloudflare-token"},
          models: [@model]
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
    end)

    {:ok, _, token} = Keys.create_key(%{name: "workers-ai-wire"})
    Keys.warm_cache()
    %{token: token}
  end

  for dialect <- [:openai_chat, :anthropic], stream <- [false, true] do
    test "#{dialect} #{stream} keeps account path, full model identity, usage and tool replay", %{
      token: token
    } do
      dialect = unquote(dialect)
      stream = unquote(stream)
      body = body(dialect, stream)
      {conn, row} = post(token, dialect, body)
      assert conn.status == 200
      assert conn.resp_body =~ "call_lookup"
      assert_upstream()
      assert row.backend_id == "workers-ai-wire"
      assert row.resolved_model == @model
      assert row.usage["input_tokens"] == 10
      assert row.usage["output_tokens"] == 2

      assert row.egress_path ==
               unquote(if(dialect == :openai_chat, do: "passthrough", else: "req_llm"))

      replay = replay(dialect)

      {answer, _} = post(token, dialect, Map.update!(body, "messages", &(&1 ++ replay)))
      assert answer.status == 200
      assert answer.resp_body =~ "Paris"
      assert_receive {:workers_ai, @path, _, upstream}

      assert Enum.any?(
               upstream["messages"],
               &(&1["role"] == "tool" and &1["tool_call_id"] == "call_lookup")
             )
    end
  end

  test "matching Chat preserves options and opaque extension fields", %{token: token} do
    input =
      body(:openai_chat, false)
      |> Map.put("options", %{"rejectIfBusy" => true})
      |> Map.put("cloudflare_extension", %{"nested" => [1, 2]})

    {conn, _} = post(token, :openai_chat, input)
    assert conn.status == 200
    upstream = assert_upstream()
    assert upstream["options"] == input["options"]
    assert upstream["cloudflare_extension"] == input["cloudflare_extension"]
  end

  @tag no_usage: true
  test "missing usage stays unknown", %{token: token} do
    {conn, row} = post(token, :openai_chat, body(:openai_chat, false))
    assert conn.status == 200
    assert row.usage == nil
    assert row.cost_usd == nil
    assert row.unpriced
  end

  for status <- [401, 403, 429, 503], dialect <- [:openai_chat, :anthropic] do
    @tag error: status
    test "#{dialect} surfaces #{status} without retry or invented usage", %{token: token} do
      {conn, row} = post(token, unquote(dialect), body(unquote(dialect), false))

      assert conn.status ==
               if(unquote(dialect) == :anthropic and unquote(status) == 503,
                 do: 529,
                 else: unquote(status)
               )

      assert row.usage == nil
      assert_upstream()
      refute_received {:workers_ai, _, _, _}
      if unquote(status) == 429, do: assert(get_resp_header(conn, "retry-after") == ["7"])
    end
  end

  defp post(token, dialect, body) do
    session = "workers-ai-#{System.unique_integer([:positive])}"
    path = if dialect == :openai_chat, do: "/v1/chat/completions", else: "/v1/messages"

    conn =
      conn(:post, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    Observe.sync()
    {conn, Repo.one!(from r in RequestRecord, where: r.session_id == ^session)}
  end

  defp assert_upstream do
    assert_receive {:workers_ai, @path, headers, body}
    assert {"authorization", "Bearer synthetic-cloudflare-token"} in headers
    assert body["model"] == @model
    body
  end

  defp replay(:openai_chat),
    do: [
      %{"role" => "assistant", "content" => nil, "tool_calls" => [tool()]},
      %{"role" => "tool", "tool_call_id" => "call_lookup", "content" => "Paris"}
    ]

  defp replay(:anthropic),
    do: [
      %{
        "role" => "assistant",
        "content" => [
          %{"type" => "tool_use", "id" => "call_lookup", "name" => "lookup", "input" => %{}}
        ]
      },
      %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => "call_lookup", "content" => "Paris"}
        ]
      }
    ]

  defp body(dialect, stream) do
    tool =
      if dialect == :openai_chat,
        do: %{
          "type" => "function",
          "function" => %{
            "name" => "lookup",
            "description" => "Look up",
            "parameters" => %{"type" => "object", "properties" => %{}}
          }
        },
        else: %{
          "name" => "lookup",
          "description" => "Look up",
          "input_schema" => %{"type" => "object", "properties" => %{}}
        }

    %{
      "model" => "cloudflare_workers_ai:" <> @model,
      "stream" => stream,
      "max_tokens" => 64,
      "messages" => [%{"role" => "user", "content" => "Capital?"}],
      "tools" => [tool]
    }
  end

  defp tool,
    do: %{
      "id" => "call_lookup",
      "type" => "function",
      "function" => %{"name" => "lookup", "arguments" => "{}"}
    }

  defp stream_delta(message, true), do: message

  defp stream_delta(message, false),
    do:
      Map.update!(message, "tool_calls", &Enum.map(&1, fn call -> Map.put(call, "index", 0) end))

  defp respond(conn, body, context) do
    replay? = Enum.any?(body["messages"], &(&1["role"] == "tool"))

    message =
      if replay?,
        do: %{"role" => "assistant", "content" => "Paris"},
        else: %{"role" => "assistant", "content" => nil, "tool_calls" => [tool()]}

    finish = if replay?, do: "stop", else: "tool_calls"
    usage = %{"prompt_tokens" => 10, "completion_tokens" => 2, "total_tokens" => 12}

    response = %{
      "id" => "workers-ai-fixture",
      "object" => "chat.completion",
      "model" => @model,
      "created" => 0,
      "choices" => [%{"index" => 0, "message" => message, "finish_reason" => finish}]
    }

    response = if context[:no_usage], do: response, else: Map.put(response, "usage", usage)

    if body["stream"] do
      delta = stream_delta(message, replay?)

      event =
        Map.put(response, "choices", [
          %{"index" => 0, "delta" => delta, "finish_reason" => finish}
        ])

      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
      {:ok, conn} = chunk(conn, "data: " <> Jason.encode!(event) <> "\n\n")
      {:ok, conn} = chunk(conn, "data: [DONE]\n\n")
      conn
    else
      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(response))
    end
  end
end
