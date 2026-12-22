defmodule IxwayWeb.Plugs.GatewayAccessProgramsTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @openai_model "gpt-6-sol"
  @claude_model "claude-private-preview-fixture"
  @program_response ~s({"id":"resp_fixture","object":"response","status":"completed","model":"gpt-6-sol","access_programs":{"cyber":"daybreak_blue"},"output":[]})
  @program_denied ~s({"error":{"message":"Project access is required","code":"access_program_not_enabled"}})

  setup context do
    owner = self()

    upstream = fn conn, _opts ->
      {:ok, body, conn} = read_body(conn)
      send(owner, {:upstream, conn.request_path, conn.req_headers, body})
      respond(conn, Jason.decode!(body), context[:program_denied])
    end

    server = start_supervised!({Bandit, plug: upstream, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"

    chat = %{
      id: "openai-chat",
      provider: :openai,
      dialect: :openai_chat,
      models: [@openai_model],
      base_url: url,
      auth: {:bearer, "synthetic-project-key"},
      priority: 10
    }

    responses = %{chat | id: "openai-responses", dialect: :responses, priority: 20}

    claude = %{
      id: "claude-messages",
      provider: :anthropic,
      dialect: :anthropic,
      models: [@claude_model],
      base_url: url,
      auth: :client_passthrough
    }

    original = Application.get_env(:ixway, Ixway.Gateway)
    backends = if context[:chat_only], do: [chat], else: [chat, responses, claude]

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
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

    {:ok, _, token} = Keys.create_key(%{name: "access-program-wire"})
    Keys.warm_cache()
    %{token: token}
  end

  for stream <- [false, true] do
    @tag :regression
    test "Responses preserves the program request and result with stream=#{stream}", %{
      token: token
    } do
      stream = unquote(stream)
      body = responses_body("daybreak_blue", stream)

      reply =
        post(token, "/v1/responses", body, [
          {"openai-organization", "org_fixture"},
          {"openai-project", "proj_fixture"},
          {"authorization", "Bearer caller-credential"}
        ])

      assert reply.status == 200
      assert reply.resp_body == response_body(stream)
      assert_receive {:upstream, "/v1/responses", headers, ^body}
      assert {"openai-organization", "org_fixture"} in headers
      assert {"openai-project", "proj_fixture"} in headers

      assert Enum.filter(headers, &(elem(&1, 0) == "authorization")) == [
               {"authorization", "Bearer synthetic-project-key"}
             ]

      assert %{"attempts" => [skipped, served]} = routing_decision(reply)
      assert %{"target" => %{"backend" => "openai-chat"}, "outcome" => outcome} = skipped
      assert outcome["reason"] == "access_programs_require_responses"

      assert %{
               "target" => %{"backend" => "openai-responses"},
               "outcome" => %{"kind" => "relayed"}
             } = served

      refute_received {:upstream, "/v1/chat/completions", _, _}
      refute Registry.cooled_down?("openai-chat")
    end
  end

  @tag :chat_only
  test "an explicit Standard program requires a native Responses endpoint too", %{token: token} do
    reply = post(token, "/v1/responses", responses_body("standard", false))

    assert reply.status == 404

    assert Jason.decode!(reply.resp_body)["error"]["message"] ==
             "access_programs requires a native Responses backend for this model"

    refute_received {:upstream, _, _, _}
    refute Registry.cooled_down?("openai-chat")
  end

  @tag :program_denied
  test "a provider's access denial keeps its status, code and request ID", %{token: token} do
    body = responses_body("daybreak_blue", false)
    reply = post(token, "/v1/responses", body)

    assert reply.status == 403
    assert reply.resp_body == @program_denied
    assert get_resp_header(reply, "x-request-id") == ["req_fixture"]
    assert_receive {:upstream, "/v1/responses", _, ^body}
    refute_received {:upstream, _, _, _}
    refute Registry.cooled_down?("openai-responses")
  end

  test "Messages relays exact private model IDs, workspace headers and short-lived bearer tokens",
       %{token: token} do
    body =
      ~s({ "model":"#{@claude_model}", "max_tokens":128, "thinking":{"type":"adaptive"}, "messages":[{"role":"user","content":"Hello"}] })

    for credential_headers <- [
          [{"authorization", "Bearer synthetic-short-lived-token"}],
          [{"x-api-key", "synthetic-personal-key"}, {"anthropic-workspace-id", "wrkspc_fixture"}]
        ] do
      protocol_headers = [{"anthropic-version", "2026-10-21"}, {"anthropic-beta", "fixture-beta"}]
      reply = post(token, "/v1/messages", body, protocol_headers ++ credential_headers)

      assert reply.status == 200
      assert get_resp_header(reply, "anthropic-workspace-id") == ["wrkspc_fixture"]
      assert_receive {:upstream, "/v1/messages", headers, ^body}

      assert Enum.sort(Enum.filter(headers, &(elem(&1, 0) in ~w(authorization x-api-key)))) ==
               Enum.filter(credential_headers, &(elem(&1, 0) in ~w(authorization x-api-key)))

      assert Enum.all?(protocol_headers ++ credential_headers, &(&1 in headers))
      refute List.keymember?(headers, "x-ixway-key", 0)
    end
  end

  defp post(token, path, body, headers \\ []) do
    Enum.reduce(headers, conn(:post, path, body), fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-ixway-key", token)
    |> Gateway.call([])
  end

  defp responses_body(program, stream) do
    ~s({ "model":"#{@openai_model}", "input":"Hello", "stream":#{stream}, "safety_identifier":"fixture-user", "access_programs":{"cyber":"#{program}"} })
  end

  defp respond(%{request_path: "/v1/responses"} = conn, _body, true) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("x-request-id", "req_fixture")
    |> send_resp(403, @program_denied)
  end

  defp respond(%{request_path: "/v1/responses"} = conn, %{"stream" => true}, _denied) do
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
    {:ok, conn} = chunk(conn, response_body(true))
    conn
  end

  defp respond(%{request_path: "/v1/responses"} = conn, _body, _denied) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, @program_response)
  end

  defp respond(%{request_path: "/v1/messages"} = conn, _body, _denied) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("anthropic-workspace-id", "wrkspc_fixture")
    |> send_resp(200, ~s({"type":"message","content":[],"stop_reason":"end_turn"}))
  end

  defp respond(conn, _body, _denied), do: send_resp(conn, 500, "unexpected upstream path")

  defp response_body(false), do: @program_response

  defp response_body(true) do
    "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":#{@program_response}}\n\n"
  end

  defp routing_decision(reply) do
    Observe.sync()
    [request_id] = get_resp_header(reply, "x-ixway-request-id")
    Repo.get!(RequestRecord, request_id).routing_decision
  end
end
