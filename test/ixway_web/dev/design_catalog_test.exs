defmodule IxwayWeb.Dev.DesignCatalogTest do
  # dev_routes is off in test, so the routes do not exist: the LiveView is
  # mounted in isolation and the controller action is called directly.
  use IxwayWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.Dev.{DesignCards, DesignCatalogLive, DesignPreviewController}

  describe "catalog" do
    setup :register_and_log_in_user

    setup %{conn: conn} do
      {:ok, view, _html} =
        live_isolated(conn, DesignCatalogLive,
          session: %{"user_token" => get_session(conn, :user_token)}
        )

      %{view: view}
    end

    test "has a section and an index entry for every card directory", %{view: view} do
      names = DesignCards.names()

      dirs =
        DesignCards.dir()
        |> File.ls!()
        |> Enum.filter(&File.dir?(Path.join(DesignCards.dir(), &1)))

      assert Enum.sort(dirs) == names

      for name <- names do
        assert has_element?(view, "#card-#{name}"), "no section for #{name}"
        assert has_element?(view, ~s|#design-index a[href="#card-#{name}"]|)
      end
    end

    test "renders real components in both theme wrappers", %{view: view} do
      for theme <- ~w(dark light) do
        assert has_element?(view, ~s|#demo-Stat-#{theme}[data-theme="#{theme}"] .ix-stat-hero|)
        assert has_element?(view, "#demo-StatusBadge-#{theme} [data-outcome=refused]")
        assert has_element?(view, "#demo-CopyBlock-#{theme} .ix-copy-secret")
        assert has_element?(view, "#demo-SubscriptionPools-#{theme} .ix-meter.is-over")
        assert has_element?(view, "#demo-GetStarted-#{theme} .ix-steps")
        assert has_element?(view, "#demo-ChoiceControls-#{theme} input.toggle[checked]")
        assert has_element?(view, "#demo-Segmented-#{theme} [role=radiogroup] input[type=radio]")
        assert has_element?(view, "#demo-SearchablePicker-#{theme} [phx-hook=IxwayPicker] select")

        assert has_element?(
                 view,
                 "#demo-NumberInput-#{theme} input[name='inf[value_none]'][checked]"
               )

        assert has_element?(view, "#demo-DurationInput-#{theme} option[value='s'][selected]")
        assert has_element?(view, "#demo-RowMenu-#{theme} table [popover][role=menu]")
        assert has_element?(view, "#demo-AddButton-#{theme} .ix-panel button .hero-plus")

        assert has_element?(
                 view,
                 "#demo-TierBar-#{theme} ##{theme}-tier .ix-tier-seg[data-tier=output]"
               )

        assert has_element?(view, "#demo-TierBar-#{theme} ##{theme}-tier-unknown", "—")
        assert has_element?(view, "#demo-TierBar-#{theme} td ##{theme}-tier-cell.is-compact")
        assert has_element?(view, "#demo-TierBar-#{theme} ##{theme}-tier-heading .ix-tier-head")
        assert has_element?(view, "#demo-TokenTile-#{theme} ##{theme}-tokens", "48.7M")
        assert has_element?(view, "#demo-TokenTile-#{theme} ##{theme}-tokens", "86.0% cache read")
        assert has_element?(view, "#demo-Breakdown-#{theme} ##{theme}-breakdown-models-donut")
        assert has_element?(view, "#demo-Breakdown-#{theme} ##{theme}-breakdown-people-bar")

        assert has_element?(
                 view,
                 "#demo-Breakdown-#{theme} ##{theme}-breakdown-empty-empty.ix-empty"
               )

        assert has_element?(view, ~s|#demo-Stat-#{theme} ##{theme}-lead-spend[data-lead="spend"]|)

        assert has_element?(
                 view,
                 ~s|#demo-Stat-#{theme} ##{theme}-lead-tokens[data-lead="tokens"]|
               )

        assert has_element?(
                 view,
                 "#demo-Money-#{theme} ##{theme}-money-subtotal .ix-money-more",
                 "+3"
               )

        assert has_element?(view, "#demo-Money-#{theme} ##{theme}-money-unpriced", "UNPRICED")
        assert has_element?(view, "#demo-Money-#{theme} ##{theme}-money-withheld", "withheld")
        assert has_element?(view, "#demo-Money-#{theme} ##{theme}-money-estimated .ix-money-est")

        for kind <- ~w(measured estimated mixed) do
          assert has_element?(view, "#demo-BasisMarker-#{theme} [data-basis=#{kind}]")
        end

        assert has_element?(view, "#demo-Stat-#{theme} ##{theme}-stat-avoidable.ix-stat-est")
        assert has_element?(view, "#demo-BarList-#{theme} rect[data-estimated]")
        assert has_element?(view, "#demo-Donut-#{theme} g[data-estimated]")

        # The number components, each in its table and tile forms.
        assert has_element?(view, "##{theme}-token-count-value", "1,234,567")
        assert has_element?(view, "##{theme}-token-count-value", "1.23M")
        assert has_element?(view, "##{theme}-metric-number-value", "1.23k")
        assert has_element?(view, "##{theme}-metric-number-value", "1,234")
        assert has_element?(view, "##{theme}-duration-value", "412ms")
        assert has_element?(view, "##{theme}-percent-value", "63.4%")
      end
    end

    test "iframes the preview except for Directions and Cover", %{view: view} do
      assert has_element?(
               view,
               ~s|#preview-Button-light[src="/dev/design/preview/Button?theme=light"]|
             )

      refute has_element?(view, "#preview-Directions-dark")
      refute has_element?(view, "#preview-Cover-dark")
    end

    test "session-bound cards point at the real page", %{view: view} do
      assert has_element?(view, ~s|#card-FlameGraph-note a[href="/sessions"]|)
    end
  end

  describe "preview controller" do
    test "serves a card with the stylesheet and the requested theme", %{conn: conn} do
      conn = DesignPreviewController.show(conn, %{"card" => "Stat", "theme" => "light"})

      assert conn.status == 200
      body = conn.resp_body
      assert body =~ ~s(<html data-theme="light">)
      assert body =~ ~s(href="/assets/css/app.css")
      assert body =~ "ix-stat-hero"
    end

    test "defaults to dark and ignores an unknown theme", %{conn: conn} do
      conn = DesignPreviewController.show(conn, %{"card" => "Stat", "theme" => "x\"><script>"})
      assert conn.resp_body =~ ~s(<html data-theme="dark">)
    end

    test "strips off-origin links", %{conn: conn} do
      conn = DesignPreviewController.show(conn, %{"card" => "Directions"})

      assert conn.status == 200
      refute conn.resp_body =~ "fonts.googleapis.com"
    end

    test "404s for traversal, unknown names and file names", %{conn: conn} do
      for card <- ["../README.md", "..", "NoSuchCard", "bundle.css", "Stat/preview.html", ""] do
        assert DesignPreviewController.show(conn, %{"card" => card}).status == 404, card
      end
    end
  end
end
