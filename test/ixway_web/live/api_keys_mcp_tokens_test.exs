defmodule IxwayWeb.ApiKeysMCPTokensTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{AccessGrant, Scope, UserToken}
  alias Ixway.{Execution, Repo}
  alias Ixway.MCP.{Token, Tokens}
  alias Phoenix.LiveViewTest.TreeDOM

  setup ctx do
    {:ok, alpha} = Execution.create_project(%{name: "MCP Alpha", slug: unique_name()})
    {:ok, beta} = Execution.create_project(%{name: "MCP Beta", slug: unique_name()})
    member = user_fixture(%{role: "member"})
    Repo.insert!(%AccessGrant{user_id: member.id, project_id: alpha.id, role: "member"})
    %{member: member, alpha: alpha, beta: beta, conn: log_in_user(ctx.conn, member)}
  end

  test "a member issues a token, sees it exactly once and finds it in the inventory", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/me/keys")
    view |> element("#keys-mcp-tab") |> render_click()
    assert_patch(view, "/me/keys?type=mcp")

    assert has_element?(view, "#mcp-token-form")
    assert has_element?(view, "#mcp-scope-self_read[checked]")
    assert has_element?(view, "#mcp-scope-admin_read[disabled]")
    assert has_element?(view, "#mcp-create", "Needs access to Settings")

    # A project member may issue keys there, which a plan can do too.
    assert has_element?(view, "label[for=mcp-scope-admin_plan]", "Plan changes")
    assert has_element?(view, "label[for=mcp-scope-admin_plan]", "approve them in Ixway")
    refute has_element?(view, "#mcp-scope-admin_plan[disabled]")
    refute has_element?(view, "#inference-key-form")
    refute has_element?(view, "#mcp-reauthenticate")

    view
    |> form("#mcp-token-form", mcp: %{all_projects: "false"})
    |> render_change()

    assert has_element?(view, "#mcp-project-#{ctx.alpha.id}")
    refute has_element?(view, "#mcp-project-#{ctx.beta.id}")

    view
    |> form("#mcp-token-form",
      mcp: %{
        name: "Claude Code",
        scopes: ["self:read", "findings"],
        all_projects: "false",
        project_ids: [ctx.alpha.id],
        expires_in_days: "7"
      }
    )
    |> render_submit()

    token = text(view, "#mcp-token-value")
    assert token =~ ~r/\Aixm_[A-Za-z0-9_-]{43}\z/

    assert text(view, "#mcp-client-command-value") =~
             "claude mcp add --scope user --transport http ixway"

    assert text(view, "#mcp-client-command-value") =~ "/api/mcp"
    assert text(view, "#mcp-client-command-value") =~ "Bearer " <> token
    assert has_element?(view, "label[for=mcp-client]", "Install in")
    assert has_element?(view, "#mcp-client option[value=claude][selected]")

    for {client, hint, wrapper, url_key} <- [
          {"cursor", "~/.cursor/mcp.json", "mcpServers", "url"},
          {"vscode", "MCP: Open User Configuration", "servers", "url"},
          {"windsurf", "~/.codeium/windsurf/mcp_config.json", "mcpServers", "serverUrl"}
        ] do
      view |> form("#mcp-client-form", mcp_install: %{client: client}) |> render_change()
      assert has_element?(view, "#mcp-client-hint", hint)
      config = Jason.decode!(text(view, "#mcp-client-command-value"))
      server = config[wrapper]["ixway"]
      assert server[url_key] == IxwayWeb.Endpoint.url() <> "/api/mcp"
      assert server["headers"] == %{"Authorization" => "Bearer " <> token}
      if client == "vscode", do: assert(server["type"] == "http")
      assert text(view, "#mcp-token-value") == token
    end

    view |> form("#mcp-client-form", mcp_install: %{client: "codex"}) |> render_change()
    assert has_element?(view, "#mcp-client-hint", "~/.codex/config.toml")
    codex = Toml.decode!(text(view, "#mcp-client-command-value"))["mcp_servers"]["ixway"]
    assert codex["url"] == IxwayWeb.Endpoint.url() <> "/api/mcp"
    assert codex["bearer_token_env_var"] == "IXWAY_MCP_TOKEN"
    refute text(view, "#mcp-client-command-value") =~ token
    assert has_element?(view, "#mcp-client-hint", "IXWAY_MCP_TOKEN")

    # Unsupported values cannot select a template or replace the credential.
    render_change(view, "mcp_client", %{"mcp_install" => %{"client" => "unknown"}})
    assert has_element?(view, "#mcp-client option[value=codex][selected]")
    assert text(view, "#mcp-token-value") == token

    view |> form("#mcp-client-form", mcp_install: %{client: "other"}) |> render_change()

    assert text(view, "#mcp-client-command-value") ==
             "URL: #{IxwayWeb.Endpoint.url()}/api/mcp\nTransport: Streamable HTTP\nAuthorization: Bearer #{token}"

    view |> form("#mcp-client-form", mcp_install: %{client: "claude"}) |> render_change()

    assert text(view, "#mcp-client-command-value") =~
             "claude mcp add --scope user --transport http ixway"

    assert text(view, "#mcp-client-command-value") =~ "Bearer " <> token
    refute has_element?(view, "#mcp-token-form")

    assert {:ok, grant} = Tokens.authenticate(token)
    assert grant.user_id == ctx.member.id
    assert grant.scopes == MapSet.new([:self_read, :findings])
    assert grant.project_ids == [ctx.alpha.id]

    row = Repo.get!(Token, grant.token_id)
    assert DateTime.diff(row.expires_at, DateTime.utc_now(:second), :day) in 6..7
    assert has_element?(view, token_row(row.id), "Claude Code")
    assert has_element?(view, token_row(row.id), "self:read, findings")
    assert has_element?(view, token_row(row.id), "MCP Alpha")

    # A second submission cannot replace the receipt.
    render_submit(view, "mcp_create", %{"mcp" => %{"name" => "Again", "scopes" => ["self:read"]}})
    assert Repo.aggregate(Token, :count) == 1

    view |> element("#mcp-dismiss-token") |> render_click()
    refute has_element?(view, "#mcp-minted")
    refute has_element?(view, "#mcp-client-form")
    refute render(view) =~ token
    assert has_element?(view, "#mcp-token-form")

    {:ok, again, html} = live(ctx.conn, ~p"/me/keys?type=mcp")
    refute html =~ token
    refute render(again) =~ token
    assert has_element?(again, token_row(row.id), "Active")
  end

  test "a role that can change nothing cannot choose admin:plan", ctx do
    analyst = user_fixture(%{role: "analyst"})
    Repo.insert!(%AccessGrant{user_id: analyst.id, project_id: ctx.alpha.id, role: "analyst"})

    {:ok, view, _} = live(log_in_user(build_conn(), analyst), ~p"/me/keys?type=mcp")

    assert has_element?(view, "#mcp-scope-admin_plan[disabled]")
    assert has_element?(view, "#mcp-create", "Needs a role that can change configuration.")
  end

  test "revoking a token stops it at once and keeps it listed", ctx do
    {:ok, meta, token} =
      Tokens.create(Scope.for_user(ctx.member), %{
        name: "Old laptop",
        scopes: ["self:read"],
        all_projects: true
      })

    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=mcp")
    assert has_element?(view, token_row(meta.id), "Every project you can read")
    assert has_element?(view, token_row(meta.id), "Never")

    view |> element("#mcp-revoke-#{meta.id}") |> render_click()

    assert Tokens.authenticate(token) == :error
    assert has_element?(view, token_row(meta.id), "Revoked")
    refute has_element?(view, "#mcp-revoke-#{meta.id}")
  end

  test "a lapsed sign-in can review and revoke but not create", ctx do
    {:ok, meta, _token} =
      Tokens.create(Scope.for_user(ctx.member), %{
        name: "Desktop",
        scopes: ["self:read"],
        all_projects: true
      })

    Repo.update_all(from(t in UserToken, where: t.user_id == ^ctx.member.id),
      set: [
        authenticated_method: "magic_link",
        mfa_verified_at: nil
      ]
    )

    {:ok, view, _} = live(ctx.conn, ~p"/me/keys?type=mcp")
    assert has_element?(view, "#mcp-reauthenticate", "Sign in again")

    assert has_element?(
             view,
             ~s(#mcp-unlock[href="/users/log-in?return_to=%2Fme%2Fkeys%3Ftype%3Dmcp"])
           )

    assert has_element?(view, "#mcp-token-form button[type=submit][disabled]")

    render_submit(view, "mcp_create", %{
      "mcp" => %{"name" => "Forged", "scopes" => ["self:read"], "all_projects" => "true"}
    })

    assert has_element?(view, "#keys-error", "recent authentication")
    assert Repo.aggregate(Token, :count) == 1

    view |> element("#mcp-revoke-#{meta.id}") |> render_click()
    assert Repo.get!(Token, meta.id).status == "revoked"
  end

  defp text(view, selector),
    do:
      view
      |> element(selector)
      |> render()
      |> TreeDOM.normalize_to_tree()
      |> TreeDOM.to_text(false)
      |> String.trim()

  defp unique_name, do: "mcp-ui-#{System.unique_integer([:positive])}"

  defp token_row(id), do: "#mcp-token-table .masu-row:has(#mcp-token-table-row-#{id})"
end
