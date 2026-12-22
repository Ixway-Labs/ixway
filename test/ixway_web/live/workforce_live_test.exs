defmodule IxwayWeb.WorkforceLiveTest do
  @moduledoc """
  `/workforce` over `Ixway.WorkforceCorpus`: the levels conserve into one
  another, every row drills, the gate's three settings each change what is
  named, and a person's page reads top to bottom — spend, sessions, labeled,
  activity mix, confirmed code changes, replay overpay — with the
  unattributed row conserving.

  Async false: the gate reads `Ixway.Operator.Settings`, and the reads
  resolve the extraction backend from application config.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias Ixway.Execution.Project
  alias Ixway.Observe.{Extract, Output, RequestRecord, Spend}
  alias Ixway.Operator.Settings
  alias Ixway.Org
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.WorkforceCorpus
  alias IxwayWeb.{PersonProse, WorkforceLive}
  alias Phoenix.LiveView.Lifecycle

  setup :register_and_log_in_user

  setup do
    on_exit(fn ->
      for key <- Org.insights_keys(), do: {:ok, _} = Settings.reset(key, nil, "test")
    end)

    %{corpus: WorkforceCorpus.seed()}
  end

  # The page reads off the mount in a task; `render_async/1` waits for it.
  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp cell(view, selector) do
    view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
  end

  describe "the people lead" do
    test "disabled live labeling preserves the explanation and existing stored labels", %{
      conn: conn,
      corpus: c
    } do
      previous = Application.get_env(:ixway, Extract)
      Application.put_env(:ixway, Extract, backend: :off)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ixway, Extract, previous),
          else: Application.delete_env(:ixway, Extract)
      end)

      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")
      assert has_element?(view, "#workforce-extraction-off", "Live labeling is disabled")

      assert has_element?(
               view,
               "#workforce-extraction-off",
               "Existing stored labels remain available"
             )

      refute has_element?(view, "#workforce-extraction-off", "stay empty")
      assert has_element?(view, "#workforce-summary-purpose-top")
    end

    test "the org opens on spend by person with the conserving table behind the toggle", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn, ~p"/workforce")

      assert has_element?(view, "main h1", "People")
      assert has_element?(view, "[data-page-ask-context]")
      assert has_element?(view, "#workforce-children-viz-chart #workforce-children-donut")
      assert has_element?(view, "#workforce-children-donut", "Engineering")
      assert has_element?(view, "#workforce-children-donut", "Unattributed")
      assert has_element?(view, "#workforce-children-viz-table #workforce-children")
      assert has_element?(view, "#workforce-unit-#{c.engineering.id}")
    end

    test "the same bars read in tokens, input plus output, drilling where the cost bars do", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn, ~p"/workforce")

      assert has_element?(view, "#workforce-children-viz[data-measure=cost]")

      assert has_element?(
               view,
               "#workforce-children-viz-as-tokens #workforce-children-donut-tokens",
               "Engineering"
             )

      # 110 tokens a request: Engineering's four, the unattributed two.
      assert has_element?(view, "#workforce-children-donut-tokens", "440")
      assert has_element?(view, "#workforce-children-donut-tokens", "220")

      assert has_element?(
               view,
               ~s(#workforce-children-donut-tokens a[href*="org_unit=#{c.engineering.id}"])
             )

      # the table carries Input and Output apart, each summing to the total
      assert cell(view, "#workforce-unit-#{c.engineering.id} td:nth-child(6)") =~ "400"
      assert cell(view, "#workforce-unit-#{c.engineering.id} td:nth-child(7)") =~ "40"
      assert cell(view, "#workforce-unattributed td:nth-child(6)") =~ "200"
      assert cell(view, "#workforce-unattributed td:nth-child(7)") =~ "20"
      assert cell(view, "#workforce-children-total td:nth-child(6)") =~ "700"
      assert cell(view, "#workforce-children-total td:nth-child(7)") =~ "70"
    end

    test "a window nobody has read shows skeletons, not empty panels", %{conn: conn} do
      html = conn |> get(~p"/workforce") |> html_response(200)

      assert html =~ "workforce-skeleton"
      refute html =~ "workforce-children-viz"
    end

    test "a person has no children to chart", %{conn: conn, corpus: c} do
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")

      refute has_element?(view, "#workforce-children-viz")
      assert has_element?(view, "main h1", "People")
    end
  end

  describe "organization snapshot" do
    test "revisiting a window reuses the report and refresh picks up a new priced request", %{
      conn: conn,
      corpus: corpus
    } do
      first = open(conn, ~p"/workforce")
      report = :sys.get_state(first.pid).socket.assigns
      again = open(conn, ~p"/workforce")
      assert :sys.get_state(again.pid).socket.assigns.read_at == report.read_at

      previous_request!(corpus, DateTime.utc_now())
      :ok = Spend.rebuild()
      render_hook(again, "zoom", %{block: "unit", group: "engineering"})
      render_hook(again, "refresh", %{})
      render_async(again)
      updated = :sys.get_state(again.pid).socket.assigns.level.total
      assert updated.requests == report.level.total.requests + 1
      assert Decimal.equal?(updated.cost_usd, Decimal.add(report.level.total.cost_usd, "0.10"))

      state = :sys.get_state(again.pid).socket.assigns
      assert state.map_zoom == %{block: "unit", group: "engineering"}
      old_timer = report.refresh_timer
      send(again.pid, {:timeout, old_timer, :refresh_people})
      assert :sys.get_state(again.pid).socket.assigns.read_at == state.read_at

      previous_request!(corpus, DateTime.utc_now(), 100)
      :ok = Spend.rebuild()
      send(again.pid, {:timeout, state.refresh_timer, :refresh_people})
      render_async(again)
      assert :sys.get_state(again.pid).socket.assigns.level.total.requests == updated.requests + 1
    end

    test "an unchanged refresh preserves analytical panel inputs and skips timer-only updates", %{
      conn: conn
    } do
      view = open(conn, ~p"/workforce")

      panels =
        ~w(level rows trail spend_map activity sessions products waste adoption coverage identities models deltas debt)a

      before = :sys.get_state(view.pid).socket.assigns
      assert_no_page_diff(view, refresh_timer: make_ref())

      render_hook(view, "refresh", %{})
      render_async(view)
      after_refresh = :sys.get_state(view.pid).socket.assigns
      assert DateTime.after?(after_refresh.read_at, before.read_at)

      for key <- panels,
          do: assert(after_refresh[key] == before[key], "unchanged panel input #{key}")
    end

    test "a visit in a second session cannot reuse the first session's report", %{
      conn: conn,
      user: user
    } do
      first = open(conn, ~p"/workforce")
      second = open(log_in_user(build_conn(), user), ~p"/workforce")

      assert :sys.get_state(second.pid).socket.assigns.read_at !=
               :sys.get_state(first.pid).socket.assigns.read_at
    end

    test "a removed People permission stops async delivery, scheduled refresh and warm reentry",
         %{
           conn: conn,
           user: user
         } do
      view = open(conn, ~p"/workforce")
      socket = :sys.get_state(view.pid).socket
      Repo.update!(Ecto.Changeset.change(user, role: "member", people_read: false))

      assert {:halt, refused} =
               Lifecycle.handle_async(:read, {:ok, :obsolete_report}, socket)

      assert {:redirect, %{to: "/me"}} = refused.redirected

      send(view.pid, {:timeout, socket.assigns.refresh_timer, :refresh_people})
      assert_redirect(view, "/me")
      assert {:error, {:redirect, %{to: "/me"}}} = live(conn, ~p"/workforce")
    end

    test "a directory edit or tightened disclosure cannot reopen a previous report", %{
      conn: conn,
      corpus: corpus
    } do
      first = open(conn, ~p"/workforce")
      assert has_element?(first, "#workforce-person-#{corpus.shared_principal.id}")
      {:ok, _} = Org.update_unit(corpus.engineering.id, %{name: "Engineering West"})
      changed = open(conn, ~p"/workforce")
      assert has_element?(changed, "#workforce-unit-#{corpus.engineering.id}", "Engineering West")

      {:ok, _} = Settings.put("insights.individual_level", false)
      private_view = open(conn, ~p"/workforce")
      refute has_element?(private_view, "#workforce-person-#{corpus.shared_principal.id}")
      assert has_element?(private_view, "#workforce-suppressed", "individual level is off")
    end
  end

  describe "person exploration" do
    test "an individual overview carries model mix, session composition and recent output drills",
         %{conn: conn, corpus: c} do
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}&window=day")
      assert has_element?(view, "#workforce-person-overview", "Spend by model")
      assert has_element?(view, "#workforce-person-models-donut", "wf-model")
      assert has_element?(view, "#workforce-person-composition-donut", "Unsummarized")
      assert has_element?(view, "#workforce-person-output-table a[href*='/outputs/']")
      refute has_element?(view, "#workforce-map-panel")
    end

    test "recent person records page beyond the first 25 without losing the person scope", %{
      conn: conn,
      corpus: c,
      user: user
    } do
      Repo.update!(Ecto.Changeset.change(user, role: "leader", people_read: true))

      for n <- 1..27 do
        request = previous_request!(c, DateTime.add(c.now, -n, :second), 100 + n)
        request |> Ecto.Changeset.change(session_id: "person-page-#{n}") |> Repo.update!()

        Repo.insert!(%Output{
          id: Ecto.UUID.generate(),
          project_id: Project.default_id(),
          session_id: c.sessions.s1.id,
          turn_id: c.turns.t1.id,
          tool_use_id: "person-page-#{n}",
          kind: "commit",
          locator_kind: "sha",
          locator: "person-page-#{n}",
          provenance: "result",
          confidence: "exact",
          observed_at: DateTime.add(c.now, n, :second)
        })
      end

      view = open(conn, ~p"/workforce?principal=#{c.ann.id}&window=day")
      assert has_element?(view, "#workforce-sessions tbody tr")
      assert view |> element("nav[aria-label='Recent sessions pages']") |> render() =~ "Page 1"
      view |> element("nav[aria-label='Recent sessions pages'] button", "Next") |> render_click()
      render_async(view)
      assert view |> element("nav[aria-label='Recent sessions pages']") |> render() =~ "Page 2"
      assert view |> element("nav[aria-label='Recent outputs pages']") |> render() =~ "Page 1"
      view |> element("nav[aria-label='Recent outputs pages'] button", "Next") |> render_click()
      render_async(view)
      assert view |> element("nav[aria-label='Recent outputs pages']") |> render() =~ "Page 2"
      assert has_element?(view, "nav[aria-label='Recent outputs pages'] button[disabled]", "Next")

      assert render_hook(view, "person_page", %{table: "sessions", page: "bad"}) =~
               "Recent sessions"

      # Freeze the refresh state deterministically: neither a new page event
      # nor an already-delivered page result may overwrite the refresh.
      socket = :sys.get_state(view.pid).socket
      refreshing = Phoenix.Component.assign(socket, :loading?, true)

      assert {:noreply, ignored} =
               WorkforceLive.handle_event(
                 "person_page",
                 %{"table" => "sessions", "page" => "1"},
                 refreshing
               )

      assert ignored.private == refreshing.private
      assert ignored.assigns.person_pages == refreshing.assigns.person_pages
      result = {socket.assigns.filter, socket.assigns.grant, "sessions", 1, %{recent: [:stale]}}

      assert {:noreply, ignored} =
               WorkforceLive.handle_async({:person_page, "sessions"}, {:ok, result}, refreshing)

      assert ignored.assigns.sessions == refreshing.assigns.sessions

      assert {:noreply, ignored} =
               WorkforceLive.handle_async(
                 {:person_page, "outputs"},
                 {:exit, {:shutdown, :cancel}},
                 socket
               )

      assert ignored.assigns.flash == socket.assigns.flash

      render_hook(view, "refresh", %{})
      render_async(view)
      assert view |> element("nav[aria-label='Recent sessions pages']") |> render() =~ "Page 1"
      assert view |> element("nav[aria-label='Recent outputs pages']") |> render() =~ "Page 1"
    end

    test "project split keeps category colors and person groups open individual overview", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn, ~p"/workforce")
      view |> element("#workforce-map-split-repository") |> render_click()
      assert has_element?(view, "#workforce-map-legend .is-tone-session")
      view |> element("#workforce-map-split-person") |> render_click()
      assert has_element?(view, "#workforce-map", "Ann")
      render_hook(view, "zoom", %{block: "unit:#{c.engineering.id}", group: c.ann.id})

      assert has_element?(
               view,
               "#workforce-map-sessions a[href*='principal=#{c.ann.id}']",
               "Open person overview"
             )

      assert has_element?(view, "#workforce-map-session-table a[href*='#{c.sessions.s1.id}']")
    end

    test "overflow opens every session in a paginated group", %{conn: conn, corpus: c} do
      now = DateTime.utc_now()

      ids =
        for index <- 1..27 do
          session =
            Repo.insert!(%Ixway.Observe.Session{
              id: Ecto.UUID.generate(),
              asserted_key: "overflow-#{index}",
              source: "client_header",
              started_at: now,
              last_seen_at: now
            })

          request = previous_request!(c, DateTime.add(now, -index, :second))

          Repo.update_all(from(r in RequestRecord, where: r.id == ^request.id),
            set: [derived_session_id: session.id, chain_id: session.id]
          )

          session.id
        end

      view = open(conn, ~p"/workforce")

      assert has_element?(view, "#workforce-map-split-person[aria-pressed=true]")

      view
      |> element("#workforce-map button[id$='-more'][phx-value-group='#{c.ann.id}']")
      |> render_click()

      assert has_element?(
               view,
               "#workforce-map-session-table .masu-body .masu-row",
               "No output"
             )

      assert Masu.Test.total(
               view,
               IxwayWeb.GridHelpers.grid_id(view, "workforce-map-session-table")
             ) == 25

      render_hook(view, "paginate", %{table: "map-sessions", page: "2"})

      assert Masu.Test.total(
               view,
               IxwayWeb.GridHelpers.grid_id(view, "workforce-map-session-table")
             ) == 3

      assert has_element?(view, "#workforce-map-session-table a[href*='#{Enum.max(ids)}']")

      assert has_element?(
               view,
               "#workforce-map-session-table a[href*='/requests?'][href*='principal=#{c.ann.id}'][href*='session=']"
             )

      {:ok, requests, _html} =
        view
        |> element(
          "#workforce-map-session-table a[aria-label='Open requests in this session and scope'][href*='session=#{Enum.max(ids)}']"
        )
        |> render_click()
        |> follow_redirect(conn)

      assert has_element?(requests, "main h1", "Requests")

      assert requests
             |> element("#requests-table")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("tbody tr")
             |> Enum.count() == 1
    end
  end

  describe "the levels" do
    test "the organisation conserves: units + unplaced + unattributed == total", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn, ~p"/workforce")

      refute has_element?(view, "#workforce-trail")
      refute has_element?(view, "#workforce-gate")
      assert has_element?(view, "#workforce-unit-#{c.engineering.id}", "Engineering")
      assert has_element?(view, "#workforce-person-#{c.shared_principal.id}")
      assert has_element?(view, "#workforce-unattributed", "2")
      assert has_element?(view, "#workforce-children-total", "7")
      assert has_element?(view, "#workforce-spend", "0.70")
      assert has_element?(view, "#workforce-requests", "7")

      # 4 (Engineering) + 1 (the shared key's own principal) + 2 = 7.
      assert cell(view, "#workforce-unit-#{c.engineering.id} td:nth-child(3)") =~ "4"
      assert cell(view, "#workforce-person-#{c.shared_principal.id} td:nth-child(3)") =~ "1"
      assert cell(view, "#workforce-unattributed td:nth-child(3)") =~ "2"

      # The unclaimed identities are a click away, never dropped.
      assert has_element?(
               view,
               ~s(#workforce-unclaimed[href="/configure/organization?tab=unassigned"])
             )
    end

    test "a unit's level is its children plus its members, and it drills from the org", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn, ~p"/workforce")

      href =
        view
        |> element("#workforce-unit-#{c.engineering.id}-drill")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")
        |> List.first()

      assert href =~ "/workforce?"
      assert href =~ "org_unit=#{c.engineering.id}"
      assert href =~ "via=workforce"

      view = open(conn, href)
      assert has_element?(view, "[id^='filter-chip-org_unit-']", "Engineering")
      assert has_element?(view, "#workforce-trail-0", "Engineering")
      assert has_element?(view, "#workforce-unit-#{c.platform.id}", "Platform")
      assert has_element?(view, "#workforce-person-#{c.bob.id}", "Bob")
      refute has_element?(view, "#workforce-unattributed")
      assert has_element?(view, "#workforce-children-total", "4")
      assert cell(view, "#workforce-unit-#{c.platform.id} td:nth-child(3)") =~ "3"
      assert cell(view, "#workforce-unit-#{c.platform.id} td:nth-child(2)") =~ "2"

      # Adoption is withheld until the roster is marked complete.
      assert has_element?(view, "#workforce-adoption-withheld", "3")
      assert has_element?(view, "#workforce-adoption-withheld", "Roster incomplete")
      refute has_element?(view, "#workforce-adoption-stated")
      refute has_element?(view, "#workforce-not-onboarded")
    end

    test "drill from the org to a person and read it all", %{
      conn: conn,
      corpus: c
    } do
      {:ok, _} = Settings.put("insights.individual_narratives", true)
      {:ok, _} = Org.update_unit(c.platform.id, %{roster_complete: true})

      view = open(conn, ~p"/workforce?org_unit=#{c.platform.id}")
      refute has_element?(view, "#workforce-members")
      assert has_element?(view, "#workforce-adoption-percent [data-status]", "100.0% active")
      assert has_element?(view, "#workforce-adoption-stated [data-label]", "Members active")
      assert has_element?(view, "#workforce-adoption-stated [data-reading]", "2 of 2 ·")
      refute has_element?(view, "#workforce-not-onboarded")

      href =
        view
        |> element("#workforce-person-#{c.ann.id}-drill")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")
        |> List.first()

      assert href =~ "principal=#{c.ann.id}"

      view = open(conn, href)
      assert has_element?(view, "[id^='filter-chip-principal-']", "Ann")
      assert has_element?(view, "#workforce-trail-0", "Engineering")
      assert has_element?(view, "#workforce-trail-1", "Platform")
      assert has_element?(view, "#workforce-trail-2", "Ann")

      # Spend / sessions / labeled / activity mix / confirmed code changes /
      # replay overpay.
      assert has_element?(view, "#workforce-spend", "0.20")
      assert has_element?(view, "#workforce-sessions-count", "1")
      assert has_element?(view, "#workforce-coverage", "Labels 100.0%")
      assert has_element?(view, "#workforce-summary-purpose-top", "0.10")
      assert has_element?(view, "#workforce-summary-archetypes", "1")

      # The outputs tile (ADR-0067 slice 2): what shipped, the denominator,
      # the repositories, and the way into /outputs narrowed to the person.
      assert has_element?(view, "#workforce-outputs-tile", "$")
      assert has_element?(view, "#workforce-summary-outputs", "1 commit across 1 repository")

      outputs = view |> element("#workforce-summary-outputs") |> render()
      assert outputs =~ "/outputs?"
      assert outputs =~ "principal=#{c.ann.id}"
      assert outputs =~ "via=workforce"

      assert has_element?(view, "#workforce-waste", "0.04")
      assert has_element?(view, "#workforce-identities", "acct-ann")
      assert has_element?(view, "#workforce-session-#{c.sessions.s1.id}")

      # Outward drills carry the person.
      requests = view |> element("#workforce-requests") |> render()
      assert requests =~ "/requests?"
      assert requests =~ "principal=#{c.ann.id}"
      sessions = view |> element("#workforce-sessions-count") |> render()
      assert sessions =~ "/sessions?"
      assert sessions =~ "principal=#{c.ann.id}"
      waste = view |> element("#workforce-waste") |> render()
      assert waste =~ "/waste?"
      assert waste =~ "principal=#{c.ann.id}"
    end

    test "an agent principal names its owner; the unattributed remainder is a level too", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn, ~p"/workforce?principal=#{c.bot_principal.id}")
      assert has_element?(view, "#workforce-trail", "Ann's agent")
      assert has_element?(view, "#workforce-owner", "Ann")
      assert has_element?(view, "#workforce-spend", "0.10")

      view = open(conn, ~p"/workforce?principal=#{Org.unattributed_value()}")
      assert has_element?(view, "#workforce-trail-0", "Unattributed")
      assert has_element?(view, "#workforce-requests", "2")
      assert has_element?(view, "#workforce-identities", "no identity at all")
      assert has_element?(view, "#workforce-unclaimed")
    end

    test "a node that does not exist says so rather than rendering the org", %{conn: conn} do
      view = open(conn, ~p"/workforce?org_unit=#{Ecto.UUID.generate()}")
      assert has_element?(view, "#workforce-missing")
      refute has_element?(view, "#workforce-children")
    end
  end

  describe "summary pricing coverage" do
    test "all-unpriced purpose and outputs never read as measured zero", %{conn: conn, corpus: c} do
      import Ecto.Query
      Repo.update_all(from(r in RequestRecord), set: [cost_usd: nil, unpriced: true])
      :ok = Spend.rebuild()
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")
      assert has_element?(view, "#workforce-summary-purpose-top", "UNPRICED")
      assert has_element?(view, "#workforce-outputs-tile", "UNPRICED")
      refute has_element?(view, "#workforce-summary-purpose-top", "$0.00")
      refute has_element?(view, "#workforce-outputs-tile", "$0.00")
      assert has_element?(view, "#workforce-summary-outputs", "1 commit across 1 repository")
    end

    test "an unpriced scope without producing turns keeps the empty output denominator", %{
      conn: conn,
      corpus: c
    } do
      import Ecto.Query
      Repo.update_all(from(r in RequestRecord), set: [cost_usd: nil, unpriced: true])
      :ok = Spend.rebuild()
      view = open(conn, ~p"/workforce?principal=#{c.bob.id}")
      assert has_element?(view, "#workforce-summary-outputs", "nothing minted")
      refute has_element?(view, "#workforce-outputs-tile", "UNPRICED")
      refute has_element?(view, "#workforce-outputs-tile", "$0.00")
    end

    test "measured zero remains zero in both summaries", %{conn: conn, corpus: c} do
      import Ecto.Query
      Repo.update_all(from(r in RequestRecord), set: [cost_usd: Decimal.new(0), unpriced: false])
      :ok = Spend.rebuild()
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")
      assert has_element?(view, "#workforce-summary-purpose-top", "$0.00")
      assert has_element?(view, "#workforce-outputs-tile", "$0.00")
      refute has_element?(view, "#workforce-summary-purpose-top", "UNPRICED")
      refute has_element?(view, "#workforce-outputs-tile", "UNPRICED")
    end

    test "unpriced producing turns stay unknown inside a mixed priced scope", %{
      conn: conn,
      corpus: c
    } do
      import Ecto.Query

      Repo.update_all(from(r in RequestRecord, where: r.account_uuid == "acct-ann"),
        set: [cost_usd: nil, unpriced: true]
      )

      :ok = Spend.rebuild()
      view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}")
      assert has_element?(view, "#workforce-outputs-tile", "UNPRICED")
      refute has_element?(view, "#workforce-outputs-tile", "$0.00")
    end

    test "mixed scopes preserve the known producing-turn subtotal", %{conn: conn, corpus: c} do
      import Ecto.Query

      Repo.update_all(from(r in RequestRecord, where: r.account_uuid != "acct-ann"),
        set: [cost_usd: nil, unpriced: true]
      )

      :ok = Spend.rebuild()
      view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}")
      assert has_element?(view, "#workforce-outputs-tile", "$0.10")
      refute has_element?(view, "#workforce-outputs-tile", "UNPRICED")
    end
  end

  # The saved tile was hardcoded green, so a unit
  # that cost more than its baseline was painted as a win.
  describe "the saving's tone" do
    test "a scope that cost more than its baseline is not painted as a win", %{
      conn: conn,
      corpus: c
    } do
      import Ecto.Query

      Repo.update_all(from(r in RequestRecord), set: [saving_usd: Decimal.new("-0.05")])
      :ok = Spend.rebuild()

      view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}")

      assert has_element?(view, "#workforce-saved .text-warning")
      refute has_element?(view, "#workforce-saved .text-success")
    end

    test "a real saving is", %{conn: conn, corpus: c} do
      import Ecto.Query

      Repo.update_all(from(r in RequestRecord), set: [saving_usd: Decimal.new("0.05")])
      :ok = Spend.rebuild()

      view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}")
      assert has_element?(view, "#workforce-saved .text-success")
    end
  end

  describe "the gate" do
    test "individual level off: no person rows, and a person URL is an ignored chip", %{
      conn: conn,
      corpus: c
    } do
      {:ok, _} = Settings.put("insights.individual_level", false)

      view = open(conn, ~p"/workforce")
      refute has_element?(view, "#workforce-person-#{c.shared_principal.id}")
      assert has_element?(view, "#workforce-suppressed", "individual level is off")
      assert has_element?(view, "#workforce-unit-#{c.engineering.id}")

      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")
      refute has_element?(view, "#workforce-trail")
      assert has_element?(view, "#filter-ignored-principal")
      assert has_element?(view, "#workforce-person-refused")
      refute has_element?(view, "#workforce-identities")
    end

    test "a floor of three folds the two-person unit into its parent with the literal", %{
      conn: conn,
      corpus: c
    } do
      {:ok, _} = Settings.put("insights.min_group_size", 3)

      view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}")
      refute has_element?(view, "#workforce-unit-#{c.platform.id}")
      refute has_element?(view, "#workforce-person-#{c.bob.id}")
      assert has_element?(view, "#workforce-folded", "1 unit with 2 members below the floor of 3")
      assert has_element?(view, "#workforce-suppressed", "below the floor of 3")
      # The money is in the total above, never withheld.
      assert has_element?(view, "#workforce-children-total", "4")

      # Engineering itself, with three active, still shows at the org.
      view = open(conn, ~p"/workforce")
      assert has_element?(view, "#workforce-unit-#{c.engineering.id}")

      # A person is a group of one.
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")
      assert has_element?(view, "#workforce-person-refused", "floor of 3")
    end

    test "narratives off withholds the purpose and the output title beside a name", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn, ~p"/workforce?principal=#{c.bob.id}")
      assert has_element?(view, "#workforce-session-#{c.sessions.s2.id}", "purpose withheld")
      refute has_element?(view, "#workforce-sessions", "Ship the checkout page")
      # The closed vocabulary still renders.
      assert has_element?(view, "#workforce-summary-archetypes", "1")

      # Why, said once: the organization's setting, not a permission this
      # admin's role lacks. An operator cannot configure privacy, so it is
      # told who can rather than linked to a page it cannot open.
      assert has_element?(view, "#workforce-prose-withheld", "Session purposes beside a named")
      assert has_element?(view, "#workforce-prose-withheld", "Show narratives on person pages")
      assert has_element?(view, "#workforce-prose-withheld", "not a permission of a role")
      assert has_element?(view, "#workforce-prose-withheld", "someone who can configure privacy")
      refute has_element?(view, "#workforce-prose-withheld-setting")

      # An output's title is `/outputs`' to show, not this page's, on a unit
      # or beside a name.
      for path <- [
            ~p"/workforce?principal=#{c.ann.id}",
            ~p"/workforce?org_unit=#{c.platform.id}"
          ] do
        refute render(open(conn, path)) =~ "Fix the login redirect"
      end

      {:ok, _} = Settings.put("insights.individual_narratives", true)
      view = open(conn, ~p"/workforce?principal=#{c.bob.id}")
      assert has_element?(view, "#workforce-sessions", "Ship the checkout page")
      refute has_element?(view, "#workforce-prose-withheld")
    end
  end

  describe "withheld prose beside a name" do
    test "nothing labeled is nothing withheld", %{conn: conn, corpus: c} do
      # The agent's session was never labeled: no purpose exists, so the
      # page must not claim one was withheld.
      view = open(conn, ~p"/workforce?principal=#{c.bot_principal.id}")
      assert has_element?(view, "#workforce-sessions")
      refute has_element?(view, "#workforce-prose-withheld")
      refute has_element?(view, "#workforce-sessions", "purpose withheld")
    end

    test "an owner, who can configure privacy, is linked to the setting", %{
      conn: conn,
      corpus: c,
      user: user
    } do
      Repo.update!(Ecto.Changeset.change(user, role: "owner"))

      view = open(conn, ~p"/workforce?principal=#{c.bob.id}")

      assert has_element?(
               view,
               ~s(#workforce-prose-withheld-setting[href="#{PersonProse.setting_path()}"])
             )

      assert PersonProse.setting_path() ==
               "/configure/data#setting-insights-individual_narratives"
    end
  end

  describe "arriving from elsewhere" do
    test "the spend page's person row and the settings rows land here as chips", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn, ~p"/workforce?principal=#{c.bob.id}&via=spend")
      assert has_element?(view, "#scope-via", "Spend")
      assert has_element?(view, "[id^='filter-chip-principal-']", "Bob")
      assert has_element?(view, "#workforce-spend", "0.10")
    end
  end

  # The five panels other pages own are one line each here,
  # and each line opens its owner over this node and window.
  describe "adoption" do
    defp idle_member!(c, name) do
      {:ok, idle} = Org.create_principal(%{kind: "human", display_name: name})

      {:ok, _} =
        Org.create_membership(%{
          principal_id: idle.id,
          org_unit_id: c.platform.id,
          valid_from: DateTime.add(DateTime.utc_now(), -1, :day)
        })

      idle
    end

    test "not_onboarded is the placed members with no request in the window", %{corpus: c} do
      idle = idle_member!(c, "Idle Ivy")

      adoption =
        Org.adoption(
          Filter.put(
            Filter.new(:requests),
            {:org_unit, :eq, c.platform.id}
          )
        )

      assert adoption.members == 3
      assert adoption.active == 2
      assert [%{principal: %{id: id}, unit: %{id: unit_id}}] = adoption.not_onboarded
      assert id == idle.id
      assert unit_id == c.platform.id
    end

    test "a complete roster shows a percentage and who is still not active", %{
      conn: conn,
      corpus: c
    } do
      idle = idle_member!(c, "Idle Ivy")
      {:ok, _} = Org.update_unit(c.platform.id, %{roster_complete: true})

      view = open(conn, ~p"/workforce?org_unit=#{c.platform.id}")
      assert has_element?(view, "#workforce-adoption-percent [data-status]", "66.7% active")
      assert has_element?(view, "#workforce-adoption-stated [data-label]", "Members active")
      assert has_element?(view, "#workforce-adoption-stated [data-reading]", "2 of 3 ·")
      refute has_element?(view, "#workforce-adoption-withheld")
      assert has_element?(view, "#workforce-not-onboarded", "Idle Ivy")
      assert has_element?(view, "#workforce-not-onboarded", "Platform")
      refute has_element?(view, "#workforce-first-seen")

      href = view |> element("#workforce-not-onboarded-table-row-#{idle.id} a") |> render()
      assert href =~ "principal=#{idle.id}"
    end

    test "an incomplete roster states the active count and no percentage", %{
      conn: conn,
      corpus: c
    } do
      idle_member!(c, "Idle Ivy")

      view = open(conn, ~p"/workforce?org_unit=#{c.platform.id}")
      assert has_element?(view, "#workforce-adoption-withheld", "Roster incomplete")
      refute has_element?(view, "#workforce-adoption-percent")
      refute has_element?(view, "#workforce-not-onboarded")
    end

    test "past eight, the rest sit behind an N more disclosure", %{conn: conn, corpus: c} do
      for n <- 1..10, do: idle_member!(c, "Idle #{n}")
      {:ok, _} = Org.update_unit(c.platform.id, %{roster_complete: true})

      view = open(conn, ~p"/workforce?org_unit=#{c.platform.id}")
      assert has_element?(view, "#workforce-not-onboarded-more", "2 more")
      assert has_element?(view, "#workforce-not-onboarded-rest")
    end
  end

  describe "summaries that drill to their owners" do
    test "the duplicated panels are gone", %{conn: conn} do
      view = open(conn, ~p"/workforce")

      for id <- ~w(workforce-activity workforce-archetypes workforce-waste-partition
                   workforce-work-products workforce-outputs workforce-debt
                   workforce-recent-outputs workforce-top-repositories) do
        refute has_element?(view, "##{id}"), "##{id} is back on People"
      end

      assert has_element?(view, "#workforce-summaries")
      # The lead, the Spend by person table and adoption stay.
      assert has_element?(view, "#workforce-children-viz")
      assert has_element?(view, "#workforce-children")
    end

    test "each line opens its owner with the node and the window", %{conn: conn, corpus: c} do
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")

      for {id, path} <- [
            {"workforce-waste", "/waste?"},
            {"workforce-summary-debt", "/inference-debt?"},
            {"workforce-summary-purpose", "/insights?"},
            {"workforce-summary-archetypes", "/insights?"},
            {"workforce-summary-outputs", "/outputs?"}
          ] do
        href = view |> element("##{id}") |> render()
        assert href =~ path, "#{id}: #{href}"
        assert href =~ "principal=#{c.ann.id}", "#{id}: #{href}"
        assert href =~ "window=week", "#{id}: #{href}"
        assert href =~ "via=workforce", "#{id}: #{href}"
      end
    end

    test "a unit's summaries carry the unit", %{conn: conn, corpus: c} do
      view = open(conn, ~p"/workforce?org_unit=#{c.platform.id}")

      for id <- ~w(workforce-waste workforce-summary-purpose workforce-summary-outputs) do
        assert view |> element("##{id}") |> render() =~ "org_unit=#{c.platform.id}"
      end
    end

    test "the figures are the page's own reads, absence is a dash", %{conn: conn, corpus: c} do
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")
      assert has_element?(view, "#workforce-waste", "0.04")
      assert has_element?(view, "#workforce-summary-purpose-top", "0.10")
      assert has_element?(view, "#workforce-outputs-tile", "$")
      assert has_element?(view, "#workforce-summary-outputs", "1 commit across 1 repository")
      # Ann has turns but none recurred: a count of zero, not a dash.
      assert has_element?(view, "#workforce-summary-debt", "0")
      refute has_element?(view, "#workforce-summary-debt", "—")
    end
  end

  # Every tile carries its change against the previous window of
  # the same length, and the scope's inference debt has a panel.
  describe "period over period and debt" do
    test "tiles state the change against the previous window, or 'new' from nothing", %{
      conn: conn,
      corpus: c
    } do
      # The corpus is all within the last two hours; seed one of Ann's
      # requests 40 days back so the month window's previous (30-60 days
      # ago) holds $0.10 against the current $0.20.
      previous_request!(c, DateTime.add(c.now, -40, :day))
      :ok = Spend.rebuild()

      view = open(conn, ~p"/workforce?principal=#{c.ann.id}&window=month")
      refute has_element?(view, "#workforce-failed"), render(view)
      assert has_element?(view, "#workforce-spend", "0.20")
      assert has_element?(view, "#workforce-spend", "+100.0% vs previous")
      # Two requests now against one then.
      assert has_element?(view, "#workforce-requests", "+100.0% vs previous")
      # One session now, none then: new rather than infinite.
      assert has_element?(view, "#workforce-sessions-count", "new vs previous")
      assert has_element?(view, "#workforce-waste", "new vs previous")

      # An unbounded window has no previous, and the tiles read as before
      # (the 40-day-old request now counts: $0.30).
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}&window=all")
      assert has_element?(view, "#workforce-spend", "0.30")
      refute has_element?(view, "#workforce-spend", "vs previous")
      refute has_element?(view, "#workforce-requests", "vs previous")
      refute has_element?(view, "#workforce-sessions-count", "vs previous")
    end

    test "Saved states its change against the previous window too", %{conn: conn, corpus: c} do
      import Ecto.Query

      previous_request!(c, DateTime.add(c.now, -40, :day))
      Repo.update_all(from(r in RequestRecord), set: [saving_usd: Decimal.new("0.05")])
      :ok = Spend.rebuild()

      # Ann's two requests save $0.10 now against one request's $0.05 then.
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}&window=month")
      assert has_element?(view, "#workforce-saved", "$0.10")
      assert has_element?(view, "#workforce-saved", "+100.0% vs previous")
    end

    test "money compares only when both windows are wholly priced", %{conn: conn, corpus: c} do
      import Ecto.Query

      previous_request!(c, DateTime.add(c.now, -40, :day))
      Repo.update_all(from(r in RequestRecord), set: [saving_usd: Decimal.new("0.05")])

      # The previous window's one request loses its price.
      Repo.update_all(
        from(r in RequestRecord, where: r.requested_at < ^DateTime.add(c.now, -1, :day)),
        set: [cost_usd: nil, unpriced: true]
      )

      :ok = Spend.rebuild()

      view = open(conn, ~p"/workforce?principal=#{c.ann.id}&window=month")
      assert has_element?(view, "#workforce-spend", "$0.20")
      refute has_element?(view, "#workforce-spend", "vs previous")
      refute has_element?(view, "#workforce-saved", "vs previous")
      # A count still compares: two requests against one.
      assert has_element?(view, "#workforce-requests", "+100.0% vs previous")
    end

    test "an unknown saving is a dash, as on Overview and Personal", %{conn: conn, corpus: c} do
      import Ecto.Query

      Repo.update_all(from(r in RequestRecord, where: r.account_uuid == "acct-ann"),
        set: [saving_usd: nil]
      )

      Repo.update_all(
        from(r in RequestRecord,
          where: r.account_uuid == "acct-ann",
          where:
            r.id in subquery(
              from(q in RequestRecord,
                where: q.account_uuid == "acct-ann",
                select: q.id,
                limit: 1
              )
            )
        ),
        set: [cost_usd: nil, unpriced: true]
      )

      :ok = Spend.rebuild()

      # One of Ann's two requests unpriced: Spend carries the `+1`, Saved is
      # unknown and says only that.
      view = open(conn, ~p"/workforce?principal=#{c.ann.id}")
      assert has_element?(view, "#workforce-spend .ix-money-more", "1")
      assert has_element?(view, "#workforce-saved", "—")
      refute has_element?(view, "#workforce-saved", "UNPRICED")
      refute has_element?(view, "#workforce-saved .ix-money-more")
    end

    test "recurring work counts the scope's recurring tasks, read from the turns themselves",
         %{conn: conn, corpus: c} do
      view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}")
      assert has_element?(view, "#workforce-summary-debt", "0")

      # Ann's two turns and Bob's one, two sessions, open with one request.
      WorkforceCorpus.recur!([c.turns.t1, c.turns.t2, c.turns.t3])
      {:ok, _} = Settings.put("inference_debt.min_occurrences", 1)
      on_exit(fn -> {:ok, _} = Settings.reset("inference_debt.min_occurrences", nil, "test") end)

      view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}")
      assert has_element?(view, "#workforce-summary-debt", "1")

      drill = view |> element("#workforce-summary-debt") |> render()
      assert drill =~ "/inference-debt?"
      assert drill =~ "org_unit=#{c.engineering.id}"
    end
  end

  # One more of Ann's requests on the shared key at `at`, outside the
  # corpus's own two hours.
  defp previous_request!(c, at, chain_seq \\ 99) do
    Repo.insert!(%RequestRecord{
      virtual_key_id: c.keys.shared.id,
      account_uuid: "acct-ann",
      status: "ok",
      http_status: 200,
      requested_model: "wf-model",
      resolved_model: "wf-model",
      backend_id: "alpha",
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      request_class: "main",
      requested_at: at,
      completed_at: at,
      cost_usd: Decimal.new("0.10"),
      usage: %{"input_tokens" => 100, "output_tokens" => 10},
      total_input_tokens: 100,
      idempotency_key: :crypto.hash(:sha256, "wf-previous-#{at}"),
      chain_id: "wf-chain",
      chain_seq: chain_seq,
      row_hash: :crypto.hash(:sha256, "wf-previous-row-#{at}"),
      hash_version: 1,
      inserted_at: at
    })
  end
end
