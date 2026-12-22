defmodule IxwayWeb.MCP.AdminPlanEndToEndTest do
  @moduledoc """
  The `admin:plan` tools over `/api/mcp` with a real `ixm_` token: listing,
  planning a real operation that `apply_plan` does not commit, the person's
  approval and its outcome, and credential entry in both eras, including the
  `2026-07-28` URL elicitation and its retry.
  """
  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Plans
  alias Ixway.Execution.Project
  alias Ixway.MCP.{CredentialEntries, Tokens}
  alias Ixway.Repo
  alias IxwayWeb.MCPWire

  @modern "2026-07-28"
  @legacy "2025-11-25"
  @plan_tools ~w(list_operations plan_changes get_plan list_plans apply_plan
                 request_credential_entry credential_entry_status)

  defp token(user, scopes) do
    {:ok, _meta, token} =
      Tokens.create(Scope.for_user(user), %{name: "e2e", scopes: scopes, all_projects: true})

    token
  end

  defp meta(capabilities) do
    %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientInfo" => %{"name" => "e2e-harness", "version" => "1"},
      "io.modelcontextprotocol/clientCapabilities" => capabilities
    }
  end

  defp rpc(token, method, params, opts \\ []) do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    {conn, params} = era(conn, method, params, opts)

    reply =
      MCPWire.post(conn, %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

    assert reply.status == 200
    MCPWire.decode!(reply)
  end

  defp era(conn, method, params, opts) do
    case Keyword.get(opts, :era, :modern) do
      :modern ->
        conn =
          conn
          |> put_req_header("mcp-protocol-version", @modern)
          |> put_req_header("mcp-method", method)
          |> name_header(params)

        {conn, Map.put(params, "_meta", meta(Keyword.get(opts, :capabilities, %{})))}

      :legacy ->
        {put_req_header(conn, "mcp-protocol-version", @legacy), params}
    end
  end

  defp name_header(conn, %{"name" => name}), do: put_req_header(conn, "mcp-name", name)
  defp name_header(conn, _params), do: conn

  defp call(token, name, args, opts \\ []) do
    rpc(token, "tools/call", %{"name" => name, "arguments" => args}, opts)
  end

  defp structured!(reply) do
    assert %{"result" => %{"isError" => false, "structuredContent" => result}} = reply
    result
  end

  defp names(token) do
    %{"result" => %{"tools" => tools}} = rpc(token, "tools/list", %{})
    Enum.map(tools, & &1["name"])
  end

  test "admin:plan lists the plan tools; a token without it does not" do
    owner = user_fixture(%{role: "owner"})

    assert Enum.all?(@plan_tools, &(&1 in names(token(owner, ["admin:plan"]))))
    refute Enum.any?(@plan_tools, &(&1 in names(token(owner, ["admin:read", "self:read"]))))
  end

  test "a plan is saved and shown, never applied by apply_plan, and applied once approved" do
    owner = user_fixture(%{role: "owner"})
    token = token(owner, ["admin:plan"])
    slug = "w5e2e-#{System.unique_integer([:positive])}"

    plan =
      token
      |> call("plan_changes", %{
        "title" => "Create a project",
        "operations" => [
          %{"kind" => "project.create", "args" => %{"name" => "E2E W5", "slug" => slug}}
        ]
      })
      |> structured!()

    plan_id = plan["plan_id"]
    assert plan["approval_url"] == IxwayWeb.Endpoint.url() <> "/configure/mcp-changes/" <> plan_id
    assert plan["digest"] =~ ~r/\Av1-[0-9a-f]{8}(-[0-9a-f]{8}){3}\z/
    assert [%{"label" => label, "target" => target}] = plan["operations"]
    # Ixway's own label is plain; only the quoted target is data.
    assert label == "Create project"
    assert target == %{"untrusted_text" => "project " <> slug, "source" => "plan_change"}
    assert plan["instruction"] =~ "Nothing changes until"

    applied = token |> call("apply_plan", %{"plan_id" => plan_id}) |> structured!()
    assert applied["status"] == "proposed"
    assert applied["message"] =~ "Approve this plan in Ixway: " <> plan["approval_link"]
    refute Repo.get_by(Project, slug: slug)

    assert {:ok, _plan, []} = Plans.approve(Scope.for_user(owner), plan_id, plan["digest"])

    got = token |> call("get_plan", %{"plan_id" => plan_id}) |> structured!()
    assert got["status"] == "applied"
    assert [_summary] = got["outcome"]["results"]
    assert Repo.get_by(Project, slug: slug)
  end

  test "credential entry in the initialize era returns the link as text" do
    owner = user_fixture(%{role: "owner"})
    token = token(owner, ["admin:plan"])

    result =
      token
      |> call("request_credential_entry", %{"label" => "OpenAI API key"}, era: :legacy)
      |> structured!()

    assert result["url"] =~ IxwayWeb.Endpoint.url() <> "/configure/mcp-changes/credential/"
    assert result["status"] == "waiting"
  end

  test "a current-era client without URL elicitation gets the link as text" do
    owner = user_fixture(%{role: "owner"})
    token = token(owner, ["admin:plan"])

    result =
      token
      |> call("request_credential_entry", %{"label" => "OpenAI API key"},
        capabilities: %{"elicitation" => %{}}
      )
      |> structured!()

    assert result["url"] =~ "/configure/mcp-changes/credential/"
  end

  test "a current-era client declaring URL elicitation still gets the link as text" do
    owner = user_fixture(%{role: "owner"})
    token = token(owner, ["admin:plan"])
    capabilities = %{"elicitation" => %{"url" => %{}}}

    result =
      token
      |> call("request_credential_entry", %{"label" => "OpenAI API key"},
        capabilities: capabilities
      )
      |> structured!()

    prefix = IxwayWeb.Endpoint.url() <> "/configure/mcp-changes/credential/"
    assert String.starts_with?(result["url"], prefix)
    raw = String.replace_prefix(result["url"], prefix, "")
    assert CredentialEntries.raw?(raw)

    :ok = CredentialEntries.consume(Scope.for_user(owner), raw, "sk-e2e-never-shown-123")

    status =
      token
      |> call("credential_entry_status", %{"entry_id" => result["entry_id"]})
      |> structured!()

    assert status["status"] == "stored"
    assert status["secret_name"] == result["secret_name"]
    refute inspect(status) =~ "sk-e2e-never-shown-123"
  end
end
