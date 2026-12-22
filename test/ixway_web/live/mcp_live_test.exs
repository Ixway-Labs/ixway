defmodule IxwayWeb.MCPLiveTest do
  @moduledoc """
  The organization's MCP servers page, over the tree corpus with some of its
  real tool calls renamed to MCP spellings. The corpus is dated 2026-08-03,
  so the page opens with `?window=all`.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Execution.Project
  alias Ixway.Observe.{ContentBlock, MCPUsage, Session, ToolCall, ToolCallOutcome}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.TreeSnapshot

  setup_all do
    %{snapshot: TreeSnapshot.build()}
  end

  setup :register_and_log_in_user

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp seed_mcp(snapshot) do
    TreeSnapshot.restore(snapshot)

    [a, b, c | _] =
      Repo.all(from t in ToolCall, where: t.tool_name == "Bash", order_by: [t.inserted_at, t.id])

    for {call, name} <- [
          {a, "mcp__github__create_issue"},
          {b, "mcp__github__list_prs"},
          {c, "mcp__claude_ai_Gmail__search"}
        ] do
      Repo.update_all(from(t in ToolCall, where: t.id == ^call.id), set: [tool_name: name])
    end

    Repo.update_all(from(t in ToolCall, where: t.id == ^a.id), set: [is_error: true])

    Repo.update_all(from(s in Session, where: s.id == ^a.session_id),
      set: [harness: "claude_code"]
    )
  end

  test "an empty window says so instead of drawing zeroed tiles", %{conn: conn} do
    view = open(conn, ~p"/agents/mcp-servers")

    assert has_element?(view, "#mcp-empty")
    refute has_element?(view, "#mcp-figures")
  end

  test "servers, their transport and the built-in split render", %{conn: conn, snapshot: snapshot} do
    seed_mcp(snapshot)
    view = open(conn, ~p"/agents/mcp-servers?window=all")

    # The corpus also carries real MCP definitions nobody called, so the
    # server count is at least the two seeded servers.
    assert has_element?(view, "#mcp-servers")
    assert has_element?(view, "#mcp-calls", "3")
    assert has_element?(view, "#mcp-errors", "33.3%")

    github = ".masu-row:has(#mcp-servers-table-row-#{:erlang.phash2("github")})"
    gmail = ".masu-row:has(#mcp-servers-table-row-#{:erlang.phash2("claude_ai_Gmail")})"

    assert has_element?(view, github, "Unknown")
    assert has_element?(view, github, "Configured")
    assert has_element?(view, github, "Claude Code")
    assert has_element?(view, "#mcp-tools-#{:erlang.phash2("github")}", "create_issue")
    assert has_element?(view, gmail, "claude.ai Gmail")
    assert has_element?(view, gmail, "Remote")
    assert has_element?(view, gmail, "Vendor connector")

    assert has_element?(view, "#mcp-split-mcp", "3")
    assert has_element?(view, "#mcp-split-builtin")
  end

  test "a server row opens the server's page, under the same window", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_mcp(snapshot)
    view = open(conn, ~p"/agents/mcp-servers?window=all")

    github = ".masu-row:has(#mcp-servers-table-row-#{:erlang.phash2("github")})"
    assert has_element?(view, ~s(#{github} a[href="/agents/mcp-servers/github?window=all"]))
    # Called, but no github definition rode a request: the value state `—`
    # with the reason in its title, not 0.
    assert has_element?(view, github, "—")
    assert has_element?(view, ~s(#{github} [title*="never sent upfront"]))
    refute has_element?(view, github, "on demand")
  end

  test "the server page states what the wire shows and who called it", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_mcp(snapshot)
    view = open(conn, ~p"/agents/mcp-servers/github?window=all")

    assert has_element?(view, "#mcp-server-calls", "2")
    assert_no_page_diff(view)
    assert has_element?(view, "#mcp-server-origin", "Configured by the user")
    assert has_element?(view, "#mcp-server-transport", "Unknown")
    assert has_element?(view, "#mcp-server-definitions", "On demand")
    assert has_element?(view, "#mcp-server-harnesses", "Claude Code")
    assert has_element?(view, "#mcp-server-names", "mcp__github__create_issue")
    assert has_element?(view, "#mcp-server-tool-table", "list_prs")
    assert has_element?(view, "#mcp-server-no-endpoints")

    # An owner may see people: the sessions are listed and open.
    assert has_element?(view, "#mcp-server-people-table", "Unattributed")
    assert has_element?(view, ~s(#mcp-server-session-table a[href^="/sessions/"]))
    refute has_element?(view, "#mcp-server-people-hidden")
  end

  test "a transport Codex reported replaces the inference for the calls it covered", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_mcp(snapshot)

    call = Repo.one!(from t in ToolCall, where: t.tool_name == "mcp__github__list_prs")

    Repo.insert!(%ToolCallOutcome{
      id: Ecto.UUID.generate(),
      project_id: Project.default_id(),
      event_key: :crypto.strong_rand_bytes(32),
      call_id: call.tool_use_id,
      tool_name: call.tool_name,
      mcp: true,
      mcp_server: "github",
      mcp_server_origin: "https://api.githubcopilot.com",
      success: true,
      tool_call_id: call.id
    })

    view = open(conn, ~p"/agents/mcp-servers/github?window=all")

    reported = "#mcp-server-connection-0"
    assert has_element?(view, reported, "Reported by Codex")
    assert has_element?(view, reported, "https://api.githubcopilot.com")
    assert has_element?(view, reported, "public")
    assert has_element?(view, reported, "1 reported calls")
    refute has_element?(view, reported, "Unknown")

    # The other call reported nothing, so its transport is still unknown.
    inferred = "#mcp-server-connection-1"
    assert has_element?(view, inferred, "Inferred from tool names")
    assert has_element?(view, inferred, "Unknown")
    assert has_element?(view, inferred, "1 calls")
  end

  describe "servers declared to a provider" do
    setup %{snapshot: snapshot} do
      seed_mcp(snapshot)

      # The fourth Bash call is run by Anthropic's MCP connector, for a
      # server named like the client's own `github`.
      call =
        Repo.one!(
          from t in ToolCall,
            where: t.tool_name == "Bash",
            order_by: [t.inserted_at, t.id],
            limit: 1
        )

      Repo.update_all(from(t in ToolCall, where: t.id == ^call.id),
        set: [tool_name: "mcp__github__search_code"]
      )

      Repo.update_all(from(b in ContentBlock, where: b.hash == ^call.use_block_hash),
        set: [block_type: "mcp_tool_use"]
      )

      request = carrying_request(call)
      declare(request, 0, "github", "https://api.githubcopilot.com")
      declare(request, 1, "linear", "https://mcp.linear.app")

      filter = %{Filter.new(:requests) | time_range: %{window: :all, from: nil, to: nil}}
      servers = MCPUsage.report(filter, definitions: []).servers
      provider = Enum.find(servers, &(&1.label == "github" and &1.reach == "provider"))
      linear = Enum.find(servers, &(&1.label == "linear"))

      %{provider_key: provider.key, linear_key: linear.key}
    end

    test "the table keeps the provider's github apart, with its declared origin", %{
      conn: conn,
      provider_key: key
    } do
      view = open(conn, ~p"/agents/mcp-servers?window=all")

      provider = ".masu-row:has(#mcp-servers-table-row-#{:erlang.phash2(key)})"
      client = ".masu-row:has(#mcp-servers-table-row-#{:erlang.phash2("github")})"

      assert has_element?(view, provider, "Declared to Anthropic")
      assert has_element?(view, provider, "https://api.githubcopilot.com")
      assert has_element?(view, provider, "Remote")
      assert has_element?(view, ~s(#{provider} a[href="/agents/mcp-servers/#{key}?window=all"]))
      assert has_element?(view, client, "Configured")
      refute has_element?(view, client, "githubcopilot")
      assert has_element?(view, "#mcp-servers", "2 declared")
    end

    test "the provider's page states the declaration, not a connection", %{
      conn: conn,
      provider_key: key,
      linear_key: linear
    } do
      view = open(conn, ~p"/agents/mcp-servers/#{key}?window=all")

      assert has_element?(view, "#mcp-server-origin", "Declared to Anthropic")
      declared = "#mcp-server-connection-0"
      assert has_element?(view, declared, "Declared to Anthropic")
      assert has_element?(view, declared, "https://api.githubcopilot.com")
      assert has_element?(view, declared, "public")
      assert has_element?(view, declared, "token sent")
      assert has_element?(view, declared, "1 provider calls")
      refute has_element?(view, "#mcp-server-figures", "connected")

      # The client's github is a separate page, linked both ways.
      assert has_element?(
               view,
               ~s(#mcp-server-related a[href="/agents/mcp-servers/github?window=all"])
             )

      client = open(conn, ~p"/agents/mcp-servers/github?window=all")
      assert has_element?(client, "#mcp-server-calls", "2")

      assert has_element?(
               client,
               ~s(#mcp-server-related a[href="/agents/mcp-servers/#{key}?window=all"])
             )

      uncalled = open(conn, ~p"/agents/mcp-servers/#{linear}?window=all")
      assert has_element?(uncalled, "#mcp-server-connection-0", "no provider call seen")
    end

    test "an old link to a name that is only provider-reached points on", %{
      conn: conn,
      linear_key: linear
    } do
      view = open(conn, ~p"/agents/mcp-servers/linear?window=all")

      assert has_element?(view, "#mcp-server-empty")

      assert has_element?(
               view,
               ~s(#mcp-server-moved a[href="/agents/mcp-servers/#{linear}?window=all"])
             )
    end

    defp carrying_request(call) do
      Repo.one!(
        from t in Ixway.Observe.LogicalToolCall,
          join: m in Ixway.Observe.Message,
          on: m.id == coalesce(t.use_message_id, t.result_message_id),
          where: t.id == ^call.id,
          select: type(m.first_request_id, Ecto.UUID)
      )
    end

    defp declare(request_id, ordinal, label, origin) do
      request = Repo.get!(Ixway.Observe.RequestRecord, request_id)

      Repo.insert!(%Ixway.Observe.RequestMCPServer{
        gateway_request_id: request.id,
        project_id: request.project_id,
        ordinal: ordinal,
        provider: "anthropic",
        label: label,
        origin: origin,
        transport: "url",
        auth_mode: "token",
        requested_at: request.requested_at
      })
    end
  end

  test "without people access the server page counts people and names none", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_mcp(snapshot)
    user = Ixway.AccountsFixtures.user_fixture(%{role: "owner", people_read: false})
    view = open(log_in_user(conn, user), ~p"/agents/mcp-servers/github?window=all")

    assert has_element?(view, "#mcp-server-people")
    assert has_element?(view, "#mcp-server-people-hidden")
    refute has_element?(view, "#mcp-server-people-table")
    refute has_element?(view, "#mcp-server-session-table")
  end

  test "the server in the address is the page's subject, not an ignored filter", %{
    conn: conn
  } do
    view = open(conn, ~p"/agents/mcp-servers/github")
    refute has_element?(view, "[id^=filter-ignored-]")
  end

  test "a server nothing in the window names says so", %{conn: conn} do
    view = open(conn, ~p"/agents/mcp-servers/nobody")

    assert has_element?(view, "#mcp-server-empty")
    refute has_element?(view, "#mcp-server-figures")
  end

  test "the page is in the organization's navigation with one name", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/agents/mcp-servers")

    assert html =~ "MCP servers · ixway"
    assert html =~ ~s(href="/agents/mcp-servers")
  end

  # A session row links only where the session's page admits the reader. A
  # leader reads the page and its people but opens no one's session.
  describe "session links" do
    test "a finance reader with people access reads the server's sessions with no link their page refuses",
         %{
           conn: conn,
           snapshot: snapshot
         } do
      seed_mcp(snapshot)

      reader =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: true,
          content_read: false,
          export_aggregate: false
        })

      view = open(log_in_user(conn, reader), ~p"/agents/mcp-servers/github?window=all")

      assert has_element?(view, "#mcp-server-session-table [role=gridcell]")
      refute has_element?(view, ~s(#mcp-server-session-table a[href^="/sessions/"]))
    end

    test "an org-wide reader keeps every session link", %{conn: conn, snapshot: snapshot} do
      seed_mcp(snapshot)
      owner = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})
      view = open(log_in_user(conn, owner), ~p"/agents/mcp-servers/github?window=all")

      assert has_element?(view, ~s(#mcp-server-session-table a[href^="/sessions/"]))
    end
  end
end
