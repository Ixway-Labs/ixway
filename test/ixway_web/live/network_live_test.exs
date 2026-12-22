defmodule IxwayWeb.NetworkLiveTest do
  @moduledoc """
  The organization's network page, over the tree corpus with destinations
  written onto some of its real tool calls' use blocks. The corpus is dated
  2026-08-03, so the page opens with `?window=all`.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Observe.{ContentBlock, ToolCall}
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

  defp target(category, host, executed_by, via) do
    %{
      "category" => category,
      "host" => host,
      "port" => nil,
      "scheme" => "https",
      "executed_by" => executed_by,
      "confidence" => "parsed",
      "via" => via
    }
  end

  defp seed_network(snapshot) do
    TreeSnapshot.restore(snapshot)

    [a, b | _] =
      Repo.all(
        from t in ToolCall,
          where: t.tool_name == "Bash" and not is_nil(t.use_block_hash),
          order_by: [t.inserted_at, t.id]
      )

    for {call, targets} <- [
          {a, [target("vcs", "github.com", "agent", "git")]},
          {b, [target("web_search", nil, "provider", "WebSearch")]}
        ] do
      Repo.update_all(from(c in ContentBlock, where: c.hash == ^call.use_block_hash),
        set: [tool_network: %{"v" => 1, "targets" => targets}]
      )
    end

    Repo.update_all(from(t in ToolCall, where: t.id == ^a.id), set: [is_error: true])
  end

  test "the host or category in the address is the page's subject, not an ignored filter",
       %{conn: conn} do
    for path <- [~p"/agents/network/hosts/github.com", ~p"/agents/network/categories/web_search"] do
      view = open(conn, path)
      refute has_element?(view, "[id^=filter-ignored-]"), path
    end
  end

  test "an empty window says so instead of drawing zeroed tiles", %{conn: conn} do
    view = open(conn, ~p"/agents/network")

    assert has_element?(view, "#network-empty")
    refute has_element?(view, "#network-figures")
  end

  test "hosts, categories and executors render", %{conn: conn, snapshot: snapshot} do
    seed_network(snapshot)
    view = open(conn, ~p"/agents/network?window=all")

    assert has_element?(view, "#network-calls", "2")
    assert has_element?(view, "#network-hosts", "1")
    assert has_element?(view, "#network-provider", "1")
    assert has_element?(view, "#network-errors", "50.0%")

    github = ".masu-row:has(#network-hosts-table-row-#{:erlang.phash2("github.com")})"
    assert has_element?(view, github, "github.com")
    assert has_element?(view, github, "Public")
    assert has_element?(view, github, "Version control")
    assert has_element?(view, github, "Agent machine")

    assert has_element?(view, ".masu-row:has(#network-category-table-row-vcs)", "Version control")

    assert has_element?(
             view,
             ".masu-row:has(#network-category-table-row-web_search)",
             "Web search"
           )

    assert has_element?(view, "#network-category-table [role=columnheader]", "Provider")
  end

  test "a host row and a category open their pages, under the same window", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_network(snapshot)
    view = open(conn, ~p"/agents/network?window=all")

    github = ".masu-row:has(#network-hosts-table-row-#{:erlang.phash2("github.com")})"
    assert has_element?(view, ~s(#{github} a[href="/agents/network/hosts/github.com?window=all"]))

    assert has_element?(
             view,
             ~s(#network-category-table-row-web_search a[data-row-link][href="/agents/network/categories/web_search?window=all"])
           )
  end

  test "a host's page states how it was reached and who reached it", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_network(snapshot)
    view = open(conn, ~p"/agents/network/hosts/github.com?window=all")

    assert has_element?(view, "#network-target-calls", "1")
    assert has_element?(view, "#network-target-errors", "100.0%")
    assert has_element?(view, "#network-target-scope", "Public")
    assert_no_page_diff(view)
    assert has_element?(view, "#network-target-categories", "Version control")
    assert has_element?(view, "#network-target-method-table", "git")
    assert has_element?(view, "#network-target-people-table", "Unattributed")
    assert has_element?(view, ~s(#network-target-session-table a[href^="/sessions/"]))
  end

  test "a category's page lists the calls that named no host", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_network(snapshot)
    view = open(conn, ~p"/agents/network/categories/web_search?window=all")

    assert has_element?(view, "#network-target-hosts", "0")
    assert has_element?(view, "#network-target-host-table", "Without a host")
    assert has_element?(view, "#network-target-method-table", "WebSearch")
    assert_no_page_diff(view)
    assert has_element?(view, "#network-target-method-table", "Provider")
  end

  test "without people access a host's page names nobody", %{conn: conn, snapshot: snapshot} do
    seed_network(snapshot)
    user = Ixway.AccountsFixtures.user_fixture(%{role: "owner", people_read: false})
    view = open(log_in_user(conn, user), ~p"/agents/network/hosts/github.com?window=all")

    assert has_element?(view, "#network-target-people")
    assert has_element?(view, "#network-target-people-hidden")
    refute has_element?(view, "#network-target-people-table")
    refute has_element?(view, "#network-target-session-table")
  end

  test "a host nothing in the window names says so", %{conn: conn} do
    view = open(conn, ~p"/agents/network/hosts/nowhere.example")

    assert has_element?(view, "#network-target-empty")
    refute has_element?(view, "#network-target-figures")
  end

  test "the page is in the organization's navigation with one name", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/agents/network")

    assert html =~ "Network · ixway"
    assert html =~ ~s(href="/agents/network")
  end

  # A session row links only where the session's page admits the reader.
  describe "session links" do
    test "a finance reader with people access reads a host's sessions with no link their page refuses",
         %{
           conn: conn,
           snapshot: snapshot
         } do
      seed_network(snapshot)

      reader =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: true,
          content_read: false,
          export_aggregate: false
        })

      view = open(log_in_user(conn, reader), ~p"/agents/network/hosts/github.com?window=all")

      assert has_element?(view, "#network-target-session-table [role=gridcell]")
      refute has_element?(view, ~s(#network-target-session-table a[href^="/sessions/"]))
    end

    test "an org-wide reader keeps every session link", %{conn: conn, snapshot: snapshot} do
      seed_network(snapshot)
      owner = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})
      view = open(log_in_user(conn, owner), ~p"/agents/network/hosts/github.com?window=all")

      assert has_element?(view, ~s(#network-target-session-table a[href^="/sessions/"]))
    end
  end
end
