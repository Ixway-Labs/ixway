defmodule IxwayWeb.MCPOnboardingTest do
  @moduledoc """
  Where the app tells a person their coding harness can set Ixway up through
  the control MCP (ADR-0281): Settings › Setup and Connect a harness offer it
  to whoever could read Configure, and the link opens the token form with the
  scopes that person may grant already chosen.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.MCP.Tokens

  @preset "/me/keys?type=mcp&preset=setup"

  describe "an owner" do
    setup :register_and_log_in_owner

    test "Setup offers the MCP and links its guide", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/setup")

      assert has_element?(view, "#setup-mcp[data-connected=false]", "coding harness")
      assert has_element?(view, "#setup-mcp-connect[href='#{@preset}']")
      assert has_element?(view, "#setup-mcp-guide[href='/docs/coding-harness-mcp']")
    end

    test "Setup says the harness is connected once a Configure token is active", ctx do
      {:ok, _meta, _token} =
        Tokens.create(ctx.scope, %{
          name: "Laptop Claude",
          scopes: ["admin:read", "admin:plan"],
          all_projects: true
        })

      {:ok, view, _html} = live(ctx.conn, "/configure/setup")

      assert has_element?(view, "#setup-mcp[data-connected=true]", "Laptop Claude")
      assert has_element?(view, "#setup-mcp-changes[href='/configure/mcp-changes']")
      refute has_element?(view, "#setup-mcp-connect")
    end

    test "a token that only reads the person's own work does not count", ctx do
      {:ok, _meta, _token} =
        Tokens.create(ctx.scope, %{name: "Reads", scopes: ["self:read"], all_projects: true})

      {:ok, view, _html} = live(ctx.conn, "/configure/setup")
      assert has_element?(view, "#setup-mcp[data-connected=false]")
    end

    test "Connect a harness offers the MCP beside minting a key", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/keys/connect")

      assert has_element?(view, "#connect-mcp-connect[href='#{@preset}']")
    end

    test "the setup link chooses every scope, planning included", %{conn: conn} do
      {:ok, view, _html} = live(conn, @preset)

      assert has_element?(view, "#mcp-token-form")

      for scope <- ~w(self_read findings admin_read admin_plan),
          do: assert(has_element?(view, "#mcp-scope-#{scope}[checked]"), scope)

      assert view |> element("#mcp-token-form input[name='mcp[name]']") |> render() =~
               "Setup harness"
    end
  end

  describe "a member" do
    setup %{conn: conn} do
      %{conn: log_in_user(conn, user_fixture(%{role: "member"}))}
    end

    test "the setup link chooses only what the member may grant", %{conn: conn} do
      {:ok, view, _html} = live(conn, @preset)

      assert has_element?(view, "#mcp-scope-self_read[checked]")
      assert has_element?(view, "#mcp-scope-findings[checked]")
      refute has_element?(view, "#mcp-scope-admin_read[checked]")
      assert has_element?(view, "#mcp-scope-admin_read[disabled]")
    end
  end
end
