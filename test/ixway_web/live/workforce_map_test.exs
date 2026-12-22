defmodule IxwayWeb.WorkforceMapTest do
  @moduledoc """
  The spend map on `/workforce` over `Ixway.WorkforceCorpus`: blocks open
  their level, sessions open their page and are hatched when they shipped
  nothing, the split switch and the zoom are the page's state, and the
  gate's withheld blocks are never broken down.

  Async false: the gate reads `Ixway.Operator.Settings`.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.{Access, AccountsFixtures}
  alias Ixway.Accounts.Scope
  alias Ixway.Execution.Project
  alias Ixway.Observe.Extract.SessionInsight
  alias Ixway.Observe.{Output, RequestRecord}
  alias Ixway.Operator.Settings
  alias Ixway.Org
  alias Ixway.Repo
  alias Ixway.WorkforceCorpus
  alias IxwayWeb.AccessPolicy

  setup :register_and_log_in_user

  setup do
    on_exit(fn ->
      for key <- Org.insights_keys(), do: {:ok, _} = Settings.reset(key, nil, "test")
    end)

    %{corpus: WorkforceCorpus.seed()}
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp block(c, key), do: "#workforce-map-b-#{key}" |> String.replace("{eng}", c.engineering.id)

  test "the org's blocks open their level and its sessions open their page", %{
    conn: conn,
    corpus: c
  } do
    view = open(conn, ~p"/workforce")
    eng = block(c, "unit-{eng}")

    assert has_element?(view, "#workforce-map-panel", "Spend by work")
    assert has_element?(view, "#{eng}-head[href*='org_unit=#{c.engineering.id}']", "Engineering")
    assert has_element?(view, "#workforce-map-b-unattributed")

    # Person comes before sessions: Engineering's largest group is Ann.
    assert has_element?(view, "#workforce-map-split-person[aria-pressed=true]")
    assert has_element?(view, "#{eng}-g0-head", "Ann")

    # s1 committed; s2 shipped nothing and is hatched.
    s1 = "#workforce-map-frame a[href*='/sessions/#{c.sessions.s1.id}']"
    s2 = "#workforce-map-frame a[href*='/sessions/#{c.sessions.s2.id}']"
    assert has_element?(view, s1)
    refute has_element?(view, s1 <> ".is-hatched")
    assert has_element?(view, s2 <> ".is-hatched")

    # The same figures as a table, conserving to the level.
    assert has_element?(view, "#workforce-map-table", "Engineering")
    assert has_element?(view, "#workforce-map-table", "Unattributed")
  end

  test "the split switch re-cuts every block", %{conn: conn, corpus: c} do
    view = open(conn, ~p"/workforce")

    view |> element("#workforce-map-split-harness") |> render_click()

    assert has_element?(view, "#workforce-map-split-harness[aria-pressed=true]")
    assert has_element?(view, "#{block(c, "unit-{eng}")}-g0-head", "Unknown")
    assert has_element?(view, "#workforce-map-viz", "Spend by AI tool")

    view |> element("#workforce-map-split-repository") |> render_click()
    assert has_element?(view, "#workforce-map-table", "example/app")
  end

  test "session summaries label cells without PRs and appear in their tooltips", %{
    conn: conn,
    corpus: c
  } do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    view = open(conn, ~p"/workforce")
    s2 = "#workforce-map-frame a[href*='/sessions/#{c.sessions.s2.id}']"

    assert has_element?(view, s2 <> ".is-hatched", "Ship the checkout page")

    assert has_element?(
             view,
             s2 <> "[data-tip-insight='The narrative of Ship the checkout page']"
           )

    # Summaries do not change shipping status or the legacy label without a summary.
    assert has_element?(
             view,
             "#workforce-map-frame a[href*='/sessions/#{c.sessions.s1.id}']",
             "1 commit"
           )

    view
    |> element("#workforce-map-frame [phx-value-group='#{c.bob.id}']")
    |> render_click()

    assert has_element?(view, s2, "Ship the checkout page")
  end

  test "summary prose is withheld in person splits and named person blocks", %{
    conn: conn,
    corpus: c
  } do
    {:ok, _} = Settings.put("insights.individual_narratives", false)
    s2 = "#workforce-map-frame a[href*='/sessions/#{c.sessions.s2.id}']"
    fallback = "Session " <> String.slice(c.sessions.s2.id, 0, 8)
    view = open(conn, ~p"/workforce")

    assert has_element?(view, s2, fallback)
    refute has_element?(view, s2 <> "[data-tip-insight]")

    view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}&by=activity")
    assert has_element?(view, s2, fallback)
    refute has_element?(view, s2 <> "[data-tip-insight]")
  end

  test "PR titles keep priority and all titles remain in the summary tooltip", %{
    conn: conn,
    corpus: c
  } do
    {:ok, _} = Settings.put("insights.individual_narratives", true)

    for number <- [41, 42] do
      Repo.insert!(%Output{
        id: Ecto.UUID.generate(),
        project_id: Project.default_id(),
        session_id: c.sessions.s2.id,
        kind: "pull_request",
        locator_kind: "url",
        locator: "https://github.com/example/app/pull/#{number}",
        title: "Checkout change #{number}",
        provenance: "result",
        confidence: "exact",
        observed_at: DateTime.add(DateTime.utc_now(), number, :second)
      })
    end

    view = open(conn, ~p"/workforce")
    s2 = "#workforce-map-frame a[href*='/sessions/#{c.sessions.s2.id}']"
    assert has_element?(view, s2, "#41 Checkout change 41")

    assert has_element?(
             view,
             s2 <>
               "[data-tip-insight='#41 Checkout change 41 · #42 Checkout change 42 · The narrative of Ship the checkout page']"
           )

    refute has_element?(view, s2 <> ".is-hatched")
  end

  test "blank summaries keep the short session label", %{conn: conn, corpus: c} do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    Repo.update_all(SessionInsight, set: [purpose: "  ", narrative: ""])
    view = open(conn, ~p"/workforce")
    s2 = "#workforce-map-frame a[href*='/sessions/#{c.sessions.s2.id}']"

    assert has_element?(view, s2, "Session " <> String.slice(c.sessions.s2.id, 0, 8))
    refute has_element?(view, s2 <> "[data-tip-insight]")
  end

  test "a group opens full-frame and closes back to the level", %{conn: conn, corpus: c} do
    view = open(conn, ~p"/workforce")

    view |> element("#{block(c, "unit-{eng}")}-g0-head") |> render_click()

    assert has_element?(view, "#workforce-map-trail", "Engineering /")
    assert has_element?(view, "#workforce-map-trail", "Ann")

    assert has_element?(
             view,
             "#workforce-map-sessions a[href*='principal=#{c.ann.id}'][href*='window=week']",
             "Open person overview"
           )

    assert has_element?(view, "#workforce-map-frame a[href*='/sessions/#{c.sessions.s1.id}']")
    refute has_element?(view, "#workforce-map-b-unattributed")

    view |> element("#workforce-map-back") |> render_click()
    refute has_element?(view, "#workforce-map-trail")
    assert has_element?(view, "#workforce-map-b-unattributed")

    # Work remains an alternate grouping with the same session navigation.
    view |> element("#workforce-map-split-activity") |> render_click()
    view |> element("#{block(c, "unit-{eng}")}-g0-head") |> render_click()
    assert has_element?(view, "#workforce-map-trail", "implement")
    assert has_element?(view, "#workforce-map-frame a[href*='/sessions/#{c.sessions.s1.id}']")
    view |> element("#workforce-map-back") |> render_click()
    refute has_element?(view, "#workforce-map-trail")
  end

  test "people the gate withholds are one block, never broken down", %{conn: conn, corpus: c} do
    {:ok, _} = Settings.put("insights.individual_level", false)

    view = open(conn, ~p"/workforce?org_unit=#{c.engineering.id}")

    refute has_element?(view, "#workforce-map-b-principal-#{c.bob.id}")
    assert has_element?(view, "#workforce-map-b-suppressed", "1 person not shown")
    refute has_element?(view, "#workforce-map-b-suppressed-g0")
    refute has_element?(view, "#workforce-map-frame a[href*='/sessions/#{c.sessions.s2.id}']")
  end

  test "a person has no map", %{conn: conn, corpus: c} do
    view = open(conn, ~p"/workforce?principal=#{c.ann.id}")
    refute has_element?(view, "#workforce-map-panel")
  end

  # A map cell opens its session only where the session's page admits the
  # reader. A finance reader with people access reads the map and its people;
  # every session in the corpus is someone else's.
  describe "session links" do
    defp finance_with_people do
      AccountsFixtures.user_fixture(%{
        role: "finance",
        people_read: true,
        content_read: false,
        export_aggregate: false
      })
    end

    test "a reader the session pages refuse sees the map without session links", %{
      conn: conn,
      corpus: c
    } do
      view = open(log_in_user(conn, finance_with_people()), ~p"/workforce")

      assert has_element?(view, "#workforce-map-panel", "Spend by work")
      assert has_element?(view, block(c, "unit-{eng}") <> "-head")
      refute has_element?(view, "#workforce-map-frame a[href*='/sessions/']")
      refute has_element?(view, "#workforce-map-table a[href*='/sessions/']")
    end

    test "an org-wide reader opens every session from the map", %{conn: conn, corpus: c} do
      view = open(conn, ~p"/workforce")

      for s <- [c.sessions.s1, c.sessions.s2],
          do: assert(has_element?(view, "#workforce-map-frame a[href*='/sessions/#{s.id}']"))
    end
  end

  # The leader rule: a leader opens a session when they are org-wide, or when
  # every request in it belongs to people in their granted unit(s). The link
  # set follows `Ixway.MyUsage.admitted/2`.
  describe "session links for leaders" do
    defp leader(attrs \\ %{}) do
      AccountsFixtures.user_fixture(
        Map.merge(
          %{role: "leader", people_read: true, content_read: false, export_aggregate: false},
          attrs
        )
      )
    end

    defp unit_leader(unit) do
      user = leader()
      Repo.update!(Ecto.Changeset.change(user, unit_scoped: true))
      owner = Scope.for_user(AccountsFixtures.user_fixture(%{role: "owner"}))
      {:ok, _} = Access.put_unit_grant(owner, user.id, unit.id)
      Repo.reload!(user)
    end

    test "an org-wide leader opens every session in the organization", %{conn: conn, corpus: c} do
      view = open(log_in_user(conn, leader()), ~p"/workforce")

      for s <- [c.sessions.s1, c.sessions.s2],
          do: assert(has_element?(view, "#workforce-map-frame a[href*='/sessions/#{s.id}']"))
    end

    test "a unit leader opens a session inside their unit, not one outside it", %{
      conn: conn,
      corpus: c
    } do
      scope = Scope.for_user(unit_leader(c.platform))

      # Ann's s1 is in Platform; Bob's s2 sits in Engineering, above it.
      admitted =
        AccessPolicy.admitted_details(scope, [
          {:session, c.sessions.s1.id},
          {:session, c.sessions.s2.id}
        ])

      assert MapSet.member?(admitted, {:session, c.sessions.s1.id})
      refute MapSet.member?(admitted, {:session, c.sessions.s2.id})

      view = open(log_in_user(conn, unit_leader(c.platform)), ~p"/workforce")
      assert has_element?(view, "#workforce-map-frame a[href*='/sessions/#{c.sessions.s1.id}']")
      refute has_element?(view, "#workforce-map-frame a[href*='/sessions/#{c.sessions.s2.id}']")
    end

    test "a session that crosses out of the leader's unit stays closed", %{corpus: c} do
      # One of Bob's requests joins Ann's session: it now crosses into Engineering.
      import Ecto.Query

      Repo.update_all(
        from(r in RequestRecord,
          where: r.derived_session_id == ^c.sessions.s2.id,
          limit: 1
        )
        |> select([r], r.id)
        |> then(&from(r in RequestRecord, where: r.id in subquery(&1))),
        set: [derived_session_id: c.sessions.s1.id]
      )

      scope = Scope.for_user(unit_leader(c.platform))

      assert AccessPolicy.admitted_details(scope, [{:session, c.sessions.s1.id}]) ==
               MapSet.new()
    end
  end
end
