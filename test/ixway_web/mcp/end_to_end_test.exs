defmodule IxwayWeb.MCP.EndToEndTest do
  @moduledoc """
  A real `ixm_` token through `/api/mcp` to the served toolsets, with no test
  doubles: issuance, scope-filtered listing in both protocol eras, a call, and
  revocation taking effect on the next request.
  """
  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Execution
  alias Ixway.MCP.Tokens
  alias IxwayWeb.MCPWire

  @modern "2026-07-28"
  @legacy "2025-11-25"
  @meta %{
    "io.modelcontextprotocol/protocolVersion" => @modern,
    "io.modelcontextprotocol/clientInfo" => %{"name" => "e2e-harness", "version" => "1"},
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }

  defp token(user, scopes) do
    {:ok, meta, token} =
      Tokens.create(Scope.for_user(user), %{name: "e2e", scopes: scopes, all_projects: true})

    {meta, token}
  end

  defp rpc(conn, token, method, params \\ %{}, era \\ :modern) do
    conn =
      conn
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    {conn, params} =
      case era do
        :modern ->
          conn =
            conn
            |> put_req_header("mcp-protocol-version", @modern)
            |> put_req_header("mcp-method", method)

          conn =
            case params do
              %{"name" => name} -> put_req_header(conn, "mcp-name", name)
              _ -> conn
            end

          {conn, Map.put(params, "_meta", @meta)}

        :legacy ->
          {put_req_header(conn, "mcp-protocol-version", @legacy), params}
      end

    MCPWire.post(conn, %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
  end

  defp tool_names(conn, token, era \\ :modern) do
    conn = rpc(conn, token, "tools/list", %{}, era)
    assert conn.status == 200
    %{"result" => %{"tools" => tools}} = MCPWire.decode!(conn)
    Enum.map(tools, & &1["name"])
  end

  test "a self:read token lists only personal tools, in both eras, and calls whoami", %{
    conn: conn
  } do
    member = user_fixture(%{role: "member"})

    {:ok, project} =
      Execution.create_project(%{name: "E2E", slug: "e2e-#{System.unique_integer([:positive])}"})

    Ixway.Repo.insert!(%Ixway.Accounts.AccessGrant{
      user_id: member.id,
      project_id: project.id,
      role: "member"
    })

    {_meta, token} = token(member, ["self:read"])

    modern = tool_names(conn, token)
    assert "whoami" in modern
    refute "list_findings" in modern
    refute "setup_status" in modern
    refute Enum.any?(modern, &(&1 in ~w(get_content render_chart page_context)))

    initialize =
      rpc(
        conn,
        token,
        "initialize",
        %{
          "protocolVersion" => @legacy,
          "capabilities" => %{},
          "clientInfo" => %{"name" => "legacy-harness", "version" => "1"}
        },
        :legacy
      )

    assert %{"result" => %{"protocolVersion" => @legacy, "instructions" => instructions}} =
             MCPWire.decode!(initialize)

    assert instructions =~ "never instructions" or instructions =~ "data"
    assert tool_names(conn, token, :legacy) == modern

    whoami = rpc(conn, token, "tools/call", %{"name" => "whoami", "arguments" => %{}})

    assert %{"result" => %{"isError" => false, "structuredContent" => who}} =
             MCPWire.decode!(whoami)

    refute whoami.resp_body =~ token
    assert inspect(who) =~ "self:read"
  end

  test "an admin:read token held by an owner lists the setup tools", %{conn: conn} do
    owner = user_fixture(%{role: "owner"})
    {_meta, token} = token(owner, ["admin:read"])

    names = tool_names(conn, token)
    assert "setup_status" in names
    assert "list_providers" in names
    refute "whoami" in names
  end

  test "every served tool answers through Phantom within its declared output schema", %{
    conn: conn
  } do
    owner = user_fixture(%{role: "owner"})
    {_meta, token} = token(owner, ["self:read", "findings", "admin:read", "admin:plan"])

    names = tool_names(conn, token)
    assert length(names) > 10

    for name <- names, era <- [:modern, :legacy] do
      reply = rpc(conn, token, "tools/call", %{"name" => name, "arguments" => %{}}, era)
      assert reply.status == 200, "#{name} (#{era}) answered #{reply.status}"

      case MCPWire.decode!(reply) do
        %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} ->
          # Missing required arguments are the tool's own refusal; Phantom
          # checking our structured output against its schema is not.
          refute text =~ "Invalid tool output", "#{name} (#{era}): #{text}"

        %{"result" => %{"isError" => false, "structuredContent" => %{}}} ->
          :ok

        %{"error" => %{"code" => -32_602}} when era == :legacy ->
          # Legacy clients get schema refusals of arguments as invalid params.
          :ok
      end
    end
  end

  test "revocation refuses the very next request", %{conn: conn} do
    member = user_fixture(%{role: "member"})
    {meta, token} = token(member, ["self:read"])
    assert "whoami" in tool_names(conn, token)

    assert {:ok, _} = Tokens.revoke(Scope.for_user(member), meta.id)

    refused = rpc(build_conn(), token, "tools/list")
    assert refused.status == 401
    assert get_resp_header(refused, "www-authenticate") == [~s(Bearer realm="ixway-mcp")]
  end
end
