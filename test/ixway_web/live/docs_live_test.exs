defmodule IxwayWeb.DocsLiveTest do
  @moduledoc """
  `/docs` and `/docs/<page>`: the configuration guide in the app, for any
  signed-in account. The page drawn here is the test-only fixture
  (`test/support/docs/pages/docs-fixture.md`), so the assertions do not move
  when the guide's prose does.
  """

  # Sets an environment variable for one test.
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Docs
  alias Ixway.Operator.Settings

  test "requires a signed-in account", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/docs")
    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/docs/docs-fixture")
  end

  describe "signed in" do
    setup :register_and_log_in_user

    test "the index lists every page, and the header links to it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/docs")

      assert has_element?(view, ~s(main a[href="/docs/ixway"]), "Ixway Documentation")
      assert has_element?(view, ~s(main a[href="/api-docs"]), "API Documentation")
      {:ok, view, _} = live(conn, ~p"/docs/ixway")

      assert has_element?(view, "#docs-pages h2", "Routing strategies")

      for page <- Docs.pages() do
        assert has_element?(view, ~s(#docs-page-#{page.slug} a[href="/docs/#{page.slug}"]))
      end

      assert has_element?(view, ~s(header a[href="/docs"][aria-current="page"]), "Docs")
      refute has_element?(view, ~s(details#user-menu a[href="/docs"]))
    end

    test "a page's sections are anchored by their ids", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/docs/docs-fixture")

      assert has_element?(view, "#docs-article h2#defaults", "Defaults and overrides")
      assert_no_page_diff(view)
      assert has_element?(view, "#docs-article h3#notes", "Notes")
      assert has_element?(view, ~s(#docs-article a[href="/docs/docs-fixture#defaults"]))
      assert has_element?(view, ~s(main a[href="/docs/ixway"]), "All guides")
      refute has_element?(view, "#docs-nav")
      refute render(view) =~ "{#defaults}"
      refute render(view) =~ "doc: summary"
    end

    test "a long page opens with a section index; a short page has none", %{conn: conn} do
      page = Docs.page("optimization")
      top = Enum.filter(page.sections, &(&1.level == 2))
      assert length(top) >= 3

      {:ok, view, _html} = live(conn, ~p"/docs/optimization")
      assert has_element?(view, "details#docs-toc[open] summary", "On this page")

      for section <- top do
        assert has_element?(view, ~s(#docs-toc a[href="##{section.anchor}"]), section.title)
      end

      refute has_element?(view, ~s(#docs-toc a[href="#session-arm"]))

      {:ok, view, _html} = live(conn, ~p"/docs/docs-fixture")
      refute has_element?(view, "#docs-toc")
    end

    test "a page draws its diagrams in the article, named by their alt text", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/docs/docs-fixture")

      assert has_element?(
               view,
               ~s(#docs-article figure#diagram-fixture-flow svg[role="img"][aria-label^="A key's default"])
             )

      assert has_element?(view, "#diagram-fixture-flow svg text", "Key default")
    end

    # A managed install drops them: `IxwayWeb.MarkdownTest` holds the
    # renderer's half, since no session survives switching this suite's
    # installation to managed.
    test "a standalone install reads its standalone blocks", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/docs/docs-fixture")
      assert has_element?(view, "#docs-article", "you own the topology document")
    end

    test "an unknown page returns to the index", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/docs"}}} = live(conn, ~p"/docs/no-such-page")
    end

    test "the settings reference is its page's prose, then one row per setting", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/docs/settings-reference")

      assert has_element?(view, "#docs-article h2#reference")

      for key <- Settings.keys() do
        assert has_element?(view, ~s(#settings-reference tr[id="#{key}"]))
      end

      row = ~s(#settings-reference tr[id="ask.max_cost_usd_per_question"])
      assert has_element?(view, row, "IXWAY_ASK_MAX_USD")
      assert has_element?(view, row, "0.25")

      href = "ask.mode" |> Docs.for_key() |> Docs.url()
      assert has_element?(view, ~s(#settings-reference tr[id="ask.mode"] a[href="#{href}"]))
    end

    test "the settings reference never shows an installation's value", %{conn: conn} do
      System.put_env("IXWAY_ASK_MODEL", "an-installation-model")
      on_exit(fn -> System.delete_env("IXWAY_ASK_MODEL") end)

      {:ok, _view, html} = live(conn, ~p"/docs/settings-reference")
      refute html =~ "an-installation-model"
    end

    test "Configure's Docs button opens the area's guide, and a tab's own section",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/setup")
      refute has_element?(view, "#settings-docs")

      {:ok, view, _html} = live(conn, ~p"/configure/providers")

      assert has_element?(
               view,
               ~s(#settings-docs[href="/docs/providers-and-models#chatgpt-connections"])
             )

      {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=policy")
      assert has_element?(view, ~s(#settings-docs[href="/docs/routing-policy"]))

      {:ok, view, _html} = live(conn, ~p"/configure/optimization?tab=prompt_cache")
      assert has_element?(view, ~s(#settings-docs[href="/docs/optimization#prompt-cache"]))
    end
  end

  describe "guide_url/2" do
    test "every Configure area and tab opens a page or section of the guide" do
      for area <- IxwayWeb.Configure.areas(),
          tab <- [nil | Enum.map(area.tabs ++ Map.get(area, :details, []), & &1.id)] do
        url = Docs.guide_url(area.slug, tab)
        assert "/docs/" <> target = url, "#{area.slug}/#{tab} opens #{url}"
        assert Docs.section(target) || Docs.page(target), "#{area.slug}/#{tab} opens #{url}"
      end
    end

    test "an area the guide does not map opens the index" do
      assert Docs.guide_url("nowhere", nil) == "/docs"
      assert Docs.guide_url("nowhere", "tab") == "/docs"
    end
  end
end
