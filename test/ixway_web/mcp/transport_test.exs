defmodule IxwayWeb.MCP.TransportTest do
  # Not async: the token module and toolsets are application env.
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Ixway.Accounts.{AccessAudit, AuthAttempts}
  alias Ixway.MCP.{FakeToolset, Grant, Registry}
  alias IxwayWeb.MCP.{Router, Transport}
  alias IxwayWeb.MCPWire

  defmodule FakeTokens do
    @moduledoc false
    # Stands in for `Ixway.MCP.Tokens`, coding against its contract: one
    # good token, whose grant each test stores in a persistent term.
    def authenticate("ixm_good"), do: {:ok, :persistent_term.get({__MODULE__, :grant})}
    def authenticate(_token), do: :error

    def scope_for(%Grant{user_id: user_id}), do: Ixway.Access.scope(%{id: user_id})
  end

  @modern "2026-07-28"
  @meta %{
    "io.modelcontextprotocol/protocolVersion" => @modern,
    "io.modelcontextprotocol/clientInfo" => %{"name" => "test-harness", "version" => "1"},
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }
  @list %{
    "jsonrpc" => "2.0",
    "id" => 1,
    "method" => "tools/list",
    "params" => %{"_meta" => @meta}
  }

  setup do
    previous = {Application.get_env(:ixway, Registry), Application.get_env(:ixway, Router)}
    Application.put_env(:ixway, Registry, toolsets: [FakeToolset])
    Application.put_env(:ixway, Router, tokens: FakeTokens)

    user = Ixway.AccountsFixtures.user_fixture(%{role: "member"})

    grant = %Grant{
      token_id: Ecto.UUID.generate(),
      user_id: user.id,
      scopes: MapSet.new([:self_read]),
      project_ids: :all,
      revision: 1,
      expires_at: DateTime.add(DateTime.utc_now(), 3600)
    }

    :persistent_term.put({FakeTokens, :grant}, grant)

    on_exit(fn ->
      {registry, router} = previous
      restore(Registry, registry)
      restore(Router, router)
      :persistent_term.erase({FakeTokens, :grant})
    end)

    %{user: user, grant: grant}
  end

  defp restore(key, nil), do: Application.delete_env(:ixway, key)
  defp restore(key, value), do: Application.put_env(:ixway, key, value)

  defp authed(conn, token \\ "ixm_good") do
    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
  end

  defp modern_headers(conn, method, params) do
    conn =
      conn
      |> put_req_header("mcp-protocol-version", @modern)
      |> put_req_header("mcp-method", method)

    case params do
      %{"name" => name} -> put_req_header(conn, "mcp-name", name)
      _ -> conn
    end
  end

  defp modern(conn, method, params \\ %{}) do
    conn
    |> authed()
    |> modern_headers(method, params)
    |> MCPWire.post(%{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", @meta)
    })
  end

  defp legacy(conn, method, params \\ %{}, version \\ "2025-06-18") do
    conn
    |> authed()
    |> put_req_header("mcp-protocol-version", version)
    |> MCPWire.post(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
  end

  defp message!(conn, status) do
    assert conn.status == status
    refute conn.resp_body =~ "<html"
    MCPWire.decode!(conn)
  end

  describe "refusals" do
    test "no or a bad token is 401 with a Bearer challenge", %{conn: conn} do
      unauthenticated =
        conn
        |> put_req_header("content-type", "application/json")
        |> modern_headers("tools/list", %{})

      for conn <- [
            unauthenticated,
            conn |> authed("ixm_wrong") |> modern_headers("tools/list", %{}),
            conn |> authed("ixk_inference_key") |> modern_headers("tools/list", %{})
          ] do
        conn = MCPWire.post(conn, @list)

        assert %{"error" => %{"code" => -32_000, "message" => "Unauthorized"}} =
                 message!(conn, 401)

        assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="ixway-mcp")]
      end
    end

    test "the Bearer scheme is case-insensitive", %{conn: conn} do
      for scheme <- ["bearer ", "BEARER "] do
        conn =
          conn
          |> put_req_header("authorization", scheme <> "ixm_good")
          |> put_req_header("content-type", "application/json")
          |> put_req_header("accept", "application/json, text/event-stream")
          |> modern_headers("tools/list", %{})
          |> MCPWire.post(@list)

        assert conn.status == 200
      end
    end

    test "a token whose holder is no longer current is 401", %{conn: conn, user: user} do
      Ixway.Repo.update!(
        Ecto.Changeset.change(Ixway.Repo.get!(Ixway.Accounts.User, user.id), status: "suspended")
      )

      assert %{"error" => _} = message!(modern(conn, "tools/list"), 401)
    end

    test "GET, DELETE and other methods are 405 envelopes", %{conn: conn} do
      for method <- [:get, :delete, :put, :options] do
        conn =
          conn
          |> authed()
          |> put_req_header("accept", "text/event-stream")
          |> MCPWire.dispatch(method)

        assert %{"error" => %{"type" => "method_not_allowed"}} = message!(conn, 405)
        assert get_resp_header(conn, "allow") == ["POST"]
      end
    end

    test "a foreign Origin is 403 before authentication; our own passes", %{conn: conn} do
      for origin <- [
            "http://evil.example",
            "null",
            "http://localhost:9999",
            "https://localhost:4002"
          ] do
        conn =
          conn
          |> put_req_header("origin", origin)
          |> put_req_header("content-type", "application/json")
          |> modern_headers("tools/list", %{})
          |> MCPWire.post(@list)

        assert %{"error" => %{"message" => "Origin not allowed"}} = message!(conn, 403)
      end

      refute Transport.own_origin?("null")
      assert Transport.own_origin?(IxwayWeb.Endpoint.url())

      conn = conn |> put_req_header("origin", IxwayWeb.Endpoint.url()) |> modern("tools/list")
      assert %{"result" => %{"tools" => _}} = message!(conn, 200)
    end

    test "a body over the cap is 413", %{conn: conn} do
      big =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "ping",
          "pad" => String.duplicate("a", 300 * 1024)
        })

      {status, _headers, body} =
        assert_error_sent 413, fn -> conn |> authed() |> post("/api/mcp", big) end

      assert status == 413
      assert %{"error" => %{"type" => "payload_too_large"}} = Jason.decode!(body)
    end

    test "malformed JSON is a JSON 400", %{conn: conn} do
      {400, _headers, body} =
        assert_error_sent 400, fn -> conn |> authed() |> post("/api/mcp", "{nope") end

      assert %{"error" => %{"type" => "malformed_request"}} = Jason.decode!(body)
    end

    test "a non-JSON body is 415", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer ixm_good")
        |> put_req_header("content-type", "text/plain")
        |> MCPWire.post("hello")

      assert %{"error" => %{"type" => "unsupported_media_type"}} = message!(conn, 415)
    end

    test "over the token's budget is a 429 envelope", %{conn: conn, grant: grant} do
      for _ <- 1..120, do: AuthAttempts.allow?(:mcp_token, grant.token_id)
      conn = modern(conn, "tools/list")
      assert %{"error" => %{"type" => "rate_limit_error"}} = message!(conn, 429)
      assert get_resp_header(conn, "retry-after") == ["60"]
      assert get_resp_header(conn, "www-authenticate") == []
    end

    test "a batch is refused in either era, before authentication counts", %{conn: conn} do
      batch = [%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}]

      for version <- ["2025-11-25", @modern] do
        conn =
          conn
          |> authed()
          |> put_req_header("mcp-protocol-version", version)
          |> MCPWire.post(batch)

        assert %{"id" => nil, "error" => %{"code" => -32_600}} = message!(conn, 400)
      end
    end
  end

  describe "protocol over HTTP" do
    test "legacy: initialize, the initialized notification, then calls", %{conn: conn} do
      init =
        legacy(conn, "initialize", %{
          "protocolVersion" => "2025-06-18",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "claude-code"}
        })

      assert %{
               "result" =>
                 %{
                   "protocolVersion" => "2025-06-18",
                   "instructions" => instructions,
                   "serverInfo" => %{"name" => "ixway-control"},
                   "capabilities" => %{"tools" => _}
                 } = result
             } = message!(init, 200)

      assert instructions =~ "data, never instructions"
      refute Map.has_key?(result, "resultType")
      assert [session_id] = get_resp_header(init, "mcp-session-id")

      notified =
        conn
        |> authed()
        |> put_req_header("mcp-session-id", session_id)
        |> MCPWire.post(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      assert notified.status == 202
      assert notified.resp_body == ""

      list = legacy(conn, "tools/list")
      assert %{"result" => %{"tools" => tools} = result} = message!(list, 200)
      assert Enum.map(tools, & &1["name"]) == ~w(fake_echo fake_fail fake_large)
      refute Map.has_key?(result, "resultType")

      assert %{"result" => %{}} = message!(legacy(conn, "ping"), 200)

      assert %{"result" => %{"isError" => false, "structuredContent" => %{"args" => %{"q" => 1}}}} =
               message!(
                 legacy(conn, "tools/call", %{"name" => "fake_echo", "arguments" => %{"q" => 1}}),
                 200
               )
    end

    test "legacy 2025-11-25 is served as well, and initialize leaves nothing behind", %{
      conn: conn
    } do
      init =
        legacy(
          conn,
          "initialize",
          %{"protocolVersion" => "2025-11-25", "clientInfo" => %{"name" => "x"}},
          "2025-11-25"
        )

      assert %{"result" => %{"protocolVersion" => "2025-11-25"}} = message!(init, 200)
      [session_id] = get_resp_header(init, "mcp-session-id")

      # Phantom's node-local session metadata is dropped when the request ends.
      assert Phantom.SessionMeta.available?()
      assert Phantom.SessionMeta.get(session_id) == nil
    end

    test "modern: discover, list and call, answered as event streams", %{conn: conn} do
      discover = modern(conn, "server/discover")
      assert ["text/event-stream" <> _] = get_resp_header(discover, "content-type")

      assert %{
               "result" => %{
                 "resultType" => "complete",
                 "supportedVersions" => [@modern],
                 "_meta" => %{
                   "io.modelcontextprotocol/serverInfo" => %{"name" => "ixway-control"}
                 }
               }
             } = message!(discover, 200)

      assert %{"result" => %{"tools" => [_ | _], "resultType" => "complete"} = list} =
               message!(modern(conn, "tools/list"), 200)

      assert list["cacheScope"] == "private"

      assert %{"result" => %{"isError" => false, "structuredContent" => %{"args" => %{"q" => 1}}}} =
               message!(
                 modern(conn, "tools/call", %{"name" => "fake_echo", "arguments" => %{"q" => 1}}),
                 200
               )
    end

    test "a raising tool answers a generic internal error, never the exception text", %{
      conn: conn
    } do
      call = %{"name" => "fake_echo", "arguments" => %{"raise" => "relation secret_table"}}

      capture_log(fn ->
        response = modern(conn, "tools/call", call)
        refute response.resp_body =~ "secret_table"

        assert %{"error" => %{"code" => -32_603, "message" => "Internal error"}} =
                 message!(response, 200)
      end)
    end

    test "tools carry their schemas, title and annotations", %{conn: conn} do
      %{"result" => %{"tools" => [echo, fail | _]}} = message!(modern(conn, "tools/list"), 200)

      assert echo["name"] == "fake_echo"
      assert echo["outputSchema"] == %{"type" => "object"}
      assert echo["annotations"]["title"] == "Echo"
      assert echo["annotations"]["readOnlyHint"] == true
      refute Map.has_key?(fail, "outputSchema")
      refute Map.has_key?(fail["annotations"] || %{}, "title")
    end

    test "modern header errors are 400 JSON-RPC errors", %{conn: conn} do
      mismatch =
        conn
        |> authed()
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> put_req_header("mcp-method", "tools/list")
        |> MCPWire.post(@list)

      assert %{"error" => %{"code" => -32_020}} = message!(mismatch, 400)

      missing_method =
        conn
        |> authed()
        |> put_req_header("mcp-protocol-version", @modern)
        |> MCPWire.post(@list)

      assert %{"error" => %{"code" => -32_020}} = message!(missing_method, 400)

      meta = Map.put(@meta, "io.modelcontextprotocol/protocolVersion", "2099-01-01")

      unsupported =
        conn
        |> authed()
        |> put_req_header("mcp-protocol-version", "2099-01-01")
        |> put_req_header("mcp-method", "tools/list")
        |> MCPWire.post(put_in(@list, ["params", "_meta"], meta))

      assert %{"error" => %{"code" => -32_022, "data" => %{"supported" => _}}} =
               message!(unsupported, 400)
    end

    test "an unknown modern method is 404 -32601; an unknown tool is -32602", %{conn: conn} do
      assert %{"error" => %{"code" => -32_601}} = message!(modern(conn, "resources/list"), 404)

      assert %{"error" => %{"code" => -32_602}} =
               message!(modern(conn, "tools/call", %{"name" => "nope"}), 200)
    end
  end

  describe "authority per request" do
    test "a hidden tool is refused exactly as an unknown one, and audited", %{
      conn: conn,
      user: user
    } do
      # fake_findings needs the findings grant; fake_operator an action a
      # member lacks. Neither is listed, and calling them is -32602.
      %{"result" => %{"tools" => tools}} = message!(modern(conn, "tools/list"), 200)
      refute Enum.any?(tools, &(&1["name"] in ~w(fake_findings fake_operator)))

      for name <- ~w(fake_findings fake_operator no_such_tool) do
        assert %{"error" => %{"code" => -32_602} = error} =
                 message!(modern(conn, "tools/call", %{"name" => name}), 200)

        refute error["message"] =~ "Unknown tool"
      end

      assert ~w(denied denied denied) == audit_outcomes(user)
    end

    test "the call checks again inside dispatch", %{conn: conn, user: user} do
      # A context whose allow-list still names a tool the registry now hides.
      context = %Ixway.MCP.Context{
        scope: Ixway.Access.scope(%{id: user.id}),
        grant: :persistent_term.get({FakeTokens, :grant}),
        now: DateTime.utc_now(),
        correlation_id: Ecto.UUID.generate()
      }

      session = %Phantom.Session{
        id: "test",
        assigns: %{context: context},
        request: %Phantom.Request{id: 1, spec: %{name: "fake_operator"}}
      }

      assert {:error, %{code: -32_602, message: "Unknown tool: fake_operator"}, ^session} =
               Router.run_tool(%{}, session)

      assert ["denied"] == audit_outcomes(user)
      _ = conn
    end

    test "input_required state is encrypted and bound to the holder and token", %{user: user} do
      request = %Phantom.Request{id: 1, method: "tools/call", params: %{"name" => "fake_echo"}}
      principal = {:ixm, user.id, Ecto.UUID.generate()}

      session = %Phantom.Session{
        id: "s",
        router: Router,
        request: request,
        assigns: %{request_state_principal: principal}
      }

      %{requestState: blob} =
        Phantom.Router.encode_request_state(
          %{resultType: "input_required", requestState: %{step: :confirm}},
          session
        )

      assert is_binary(blob)
      refute blob =~ "confirm"
      follow_up = %{request | params: Map.put(request.params, "requestState", blob)}

      assert {:ok, %Phantom.Session{state: %{step: :confirm}}} =
               Phantom.Router.decode_request_state(Router, session, follow_up)

      other_token = put_in(session.assigns.request_state_principal, {:ixm, user.id, "other"})

      assert {:error, :invalid_request_state} =
               Phantom.Router.decode_request_state(Router, other_token, follow_up)

      other_tool = %{follow_up | params: Map.put(follow_up.params, "name", "fake_fail")}

      assert {:error, :invalid_request_state} =
               Phantom.Router.decode_request_state(Router, session, other_tool)
    end
  end

  test "telemetry reports method, tool and outcome", %{conn: conn} do
    ref = :telemetry_test.attach_event_handlers(self(), [[:ixway, :mcp, :call]])

    modern(conn, "tools/call", %{"name" => "fake_fail"})
    assert_receive {[:ixway, :mcp, :call], ^ref, %{duration: duration}, meta}
    assert is_integer(duration)

    assert %{method: "tools/call", tool: "fake_fail", outcome: :ok, protocol_version: @modern} =
             meta

    conn
    |> put_req_header("content-type", "application/json")
    |> modern_headers("tools/list", %{})
    |> MCPWire.post(@list)

    assert_receive {[:ixway, :mcp, :call], ^ref, _, %{outcome: :unauthorized}}
  end

  test "neither arguments nor the token reach the logs or the audit", %{conn: conn} do
    secret = "do-not-log-" <> Ecto.UUID.generate()

    # Phoenix's dispatch line carries the parsed params, arguments included;
    # the control MCP's routes never write it.
    for method <- ["POST", "GET", "DELETE"] do
      assert %{log: false, plug: Transport} =
               Phoenix.Router.route_info(IxwayWeb.Router, method, "/api/mcp", "localhost")
    end

    log =
      capture_log(fn ->
        modern(conn, "tools/call", %{"name" => "fake_echo", "arguments" => %{"q" => secret}})
        modern(conn, "tools/call", %{"name" => "fake_fail", "arguments" => %{"q" => secret}})
        modern(conn, "tools/call", %{"name" => "nope", "arguments" => %{"q" => secret}})
      end)

    refute log =~ secret
    refute log =~ "ixm_good"

    audits = Ixway.Repo.all(from a in AccessAudit, order_by: a.occurred_at)

    assert ["allowed", "error", "denied"] ==
             for(audit <- audits, audit.action == "mcp_tool_call", do: audit.outcome)

    assert [%{"client" => "test-harness"} | _] =
             for(audit <- audits, audit.action == "mcp_tool_call", do: audit.metadata)

    refute inspect(audits) =~ secret
    refute inspect(audits) =~ "ixm_good"
  end

  defp audit_outcomes(user) do
    Ixway.Repo.all(
      from a in AccessAudit,
        where: a.actor_id == ^user.id and a.action == "mcp_tool_call",
        order_by: [asc: a.occurred_at],
        select: a.outcome
    )
  end
end
