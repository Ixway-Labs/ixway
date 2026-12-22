defmodule IxwayWeb.InferenceDebtLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Intel.InferenceDebt
  alias Ixway.Observe.Extract.TaskTemplate
  alias Ixway.Operator.Settings
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus
  alias IxwayWeb.Drill

  setup :register_and_log_in_user

  test "renders the recommendation methodology and neither moved panel", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/inference-debt")
    render_async(view)

    assert html =~ "Recurring work"
    refute has_element?(view, "h1", "Inference debt")
    assert has_element?(view, "[data-page-ask-context]")
    refute has_element?(view, "#debt-method")
    # The default window stays a month: the page annualizes what recurred.
    assert has_element?(view, "#filter-window-month[checked]")
    # One KPI row, Spend in candidates its hero; the turns examined are the
    # scope line's, and the harness spend its table's.
    assert has_element?(view, "#debt-candidate-spend")
    assert has_element?(view, "#debt-recommendations")
    refute has_element?(view, "#debt-turns")
    refute has_element?(view, "#debt-harness-spend")
    assert has_element?(view, "#debt-harness")
    # Every candidate is a table row; there is no card grid beside it.
    refute has_element?(view, "#debt-list")
    refute has_element?(view, "#debt-candidates")
    # The latency gate moved to Gateway > Backends and the sidecar holdout to
    # Savings; neither is a recurring-work panel any more.
    refute has_element?(view, "#debt-latency-empty")
    refute has_element?(view, "#debt-latency-evaluations")
    refute has_element?(view, "#debt-holdout")
    assert has_element?(view, "#debt-empty")
  end

  test "every reader-facing name is Recurring work", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/inference-debt")
    render_async(view)

    assert has_element?(view, ~s(#debt-refresh[aria-label="Refresh recurring work"]))
    assert has_element?(view, ~s([data-page-ask-context*="Recurring work"]))
    refute has_element?(view, ~s([data-page-ask-context*="efficiency"]))
    refute render(view) =~ "inference debt"
  end

  test "period controls re-read without dropping the page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/inference-debt")

    assert view |> form("#debt-filters", %{"window" => "week"}) |> render_change() =~
             "Recurring work"

    assert_patch(view, "/inference-debt?window=week")
    render_async(view)

    {:ok, view, _html} = live(conn, ~p"/inference-debt?window=last_month")
    render_async(view)
    assert has_element?(view, "#filter-window-last_month[checked]")
  end

  describe "the filter is the URL" do
    test "a dimension the page cannot apply is an ignored chip, and a drill finds its way back",
         %{conn: conn} do
      href =
        Drill.to({:debt, Filter.new(:requests)}, %{
          window: :year,
          via: :savings
        })

      {:ok, view, _html} = live(conn, href <> "&colour=red")
      render_async(view)

      assert has_element?(view, "#filter-ignored-colour", "ignored colour=red")
      assert has_element?(view, "#filter-window-year[checked]")
      assert has_element?(view, ~s(#scope-via[href="/savings?window=year"]), "Savings")
      refute has_element?(view, "#debt-holdout")
    end
  end

  # A downgrade is a configured hypothesis priced at the candidate's list
  # rate, not a measured saving, so it is never painted as a gain.
  test "a downgrade hypothesis reads neutral, not as a saving" do
    html =
      render_component(&IxwayWeb.InferenceDebtLive.downgrade_lines/1,
        recommendation: %{
          id: "rec",
          downgrades: [
            %{
              to_model: "small-model",
              annual_saving_usd: Decimal.new("120"),
              requests: 4,
              evidence: %{delivered_sessions: 3, labeled_sessions: 3}
            }
          ],
          withheld_downgrades: [
            %{to_model: "other-model", reason: :policy_priced_comparison}
          ]
        }
      )

    assert html =~ "Downgrade to small-model might save"
    refute html =~ "text-success"
    assert html =~ "the current cost is the pricing policy&#39;s, not a declared price"
  end

  test "the page remains in the authenticated dashboard scope", %{conn: _conn} do
    assert {:error, {:redirect, %{to: "/users/log-in"}}} =
             build_conn() |> live(~p"/inference-debt")
  end

  # ADR-0064: a row names a recurring task, and the task is the set of
  # turns that opened with it — `/turns?recurrence=` lists them under this
  # page's window.
  describe "a recommendation drills to its turns" do
    setup do
      corpus = Ixway.WorkforceCorpus.seed()
      # Ann's first turn and Bob's open their sessions with the same request;
      # Ann's second turn asks it again. No tools, one wording: duplicate work.
      Ixway.WorkforceCorpus.recur!([corpus.turns.t1, corpus.turns.t2, corpus.turns.t3])
      {:ok, _} = Settings.put("inference_debt.min_occurrences", 3)
      on_exit(fn -> {:ok, _} = Settings.reset("inference_debt.min_occurrences", nil, "test") end)
      %{corpus: corpus}
    end

    # `/turns` admits an org-wide reader only.
    test "a reader Turns refuses sees the request without a Turns link", %{conn: conn} do
      leader =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "leader",
          people_read: true,
          content_read: false,
          export_aggregate: true
        })

      {:ok, view, _html} = live(log_in_user(conn, leader), ~p"/inference-debt")
      render_async(view)

      assert has_element?(view, "#debt-table")
      assert render(view) =~ WorkforceCorpus.recur_text()
      refute has_element?(view, ~s(a[href^="/turns"]))
    end

    test "the row shows the request itself and opens exactly its turns", %{
      conn: conn,
      corpus: c
    } do
      {:ok, view, _html} = live(conn, ~p"/inference-debt")
      render_async(view)

      template = TaskTemplate.key(WorkforceCorpus.recur_text())
      id = InferenceDebt.recommendation_id(template)
      digest = :crypto.hash(:sha256, WorkforceCorpus.recur_text()) |> Base.encode16(case: :lower)

      href =
        Drill.to(
          {:turns, Filter.put(Filter.new(:turns), {:recurrence, :in, [digest]})},
          %{window: :month, via: :debt}
        )

      row = ".masu-row:has(#debt-table-row-#{id})"
      assert has_element?(view, row, WorkforceCorpus.recur_text())
      # A kind is a category: a neutral chip, not an outcome colour.
      assert has_element?(view, "#{row} .badge-ghost", "Duplicate work")
      refute has_element?(view, "#{row} .badge-warning")
      assert has_element?(view, ~s(#{row} a[href="#{href}"]))
      # The Same steps share has one decimal.
      assert view |> element(row) |> render() =~ ~r/\d\.\d%/
      assert has_element?(view, "#debt-harness-empty")

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#{row} a[href='#{href}']") |> render_click()

      assert to == href
      {:ok, target, _html} = live(conn, to)
      assert has_element?(target, "#scope-via", "Recurring work")

      for turn <- [c.turns.t1, c.turns.t2, c.turns.t3],
          do: assert(has_element?(target, ".masu-row:has(#turns-table-row-#{turn.id})"))
    end
  end
end
