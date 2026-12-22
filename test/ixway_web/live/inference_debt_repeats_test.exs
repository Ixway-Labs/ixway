defmodule IxwayWeb.InferenceDebtLive.RepeatsTest do
  @moduledoc """
  Recurring work's Repeats method (`/inference-debt?method=repeats`, formerly
  Efficiency › Repetition): repeated tasks, commonality clusters and work
  done twice, each with the method chip that says how it matched, in counts
  and tokens, never a price. The old address redirects here.

  Async false like every dashboard page (global Observe state), plus the
  extraction backend config, the suite's one global.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.{ContentBlock, Extract, ToolCall}
  alias Ixway.Observe.Extract.{CallSelection, Eligibility, Insights, TurnInsight, Worker}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.TreeSnapshot

  setup_all do
    %{content_snapshot: TreeSnapshot.build(store_content: true)}
  end

  setup :register_and_log_in_user

  @async_timeout 5_000

  setup do
    original = Application.get_env(:ixway, Extract)
    Application.put_env(:ixway, Extract, backend: ExtractStubBackend)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    :ok
  end

  defp seed_and_label(snapshot) do
    session_id = TreeSnapshot.restore(snapshot)

    for turn_id <- Eligibility.eligible_turn_ids(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"turn_id" => turn_id})
            })

    for call <- CallSelection.selected_calls(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"tool_call_id" => call.id})
            })

    session_id
  end

  test "an authenticated page mounts while a background read owns the shared connection", %{
    conn: conn
  } do
    owner = self()

    reader =
      Task.async(fn ->
        Repo.checkout(fn ->
          send(owner, :sandbox_read_started)
          # Deliberate query latency exercises shared-transaction queuing.
          Repo.query!("SELECT pg_sleep(1.1)")
        end)
      end)

    assert_receive :sandbox_read_started
    {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
    Task.await(reader, @async_timeout)
    render_async(view, @async_timeout)

    assert has_element?(view, "h1", "Recurring work")
    assert has_element?(view, "#recurrence-empty")
  end

  test "each panel waits on its skeleton until its own data lands", %{
    content_snapshot: snapshot,
    conn: conn
  } do
    seed_and_label(snapshot)

    skeletons = ~w(recurrence-loading clusters-loading twice-loading)
    first_paint = conn |> get(~p"/inference-debt?method=repeats&window=all") |> html_response(200)
    document = LazyHTML.from_document(first_paint)

    for id <- skeletons, do: assert(document |> LazyHTML.query("##{id}") |> Enum.count() == 1)

    {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
    render_async(view, @async_timeout)

    for id <- skeletons, do: refute(has_element?(view, "##{id}"))
  end

  test "repeated tasks and clusters render with the method that matched them", %{
    content_snapshot: snapshot,
    conn: conn
  } do
    seed_and_label(snapshot)

    {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
    render_async(view, @async_timeout)

    assert has_element?(view, "h1", "Recurring work")
    assert has_element?(view, "#page-tab-debt[aria-current=page]")
    assert has_element?(view, ~s(#debt-method-repeats[aria-current="page"]))
    refute has_element?(view, "#page-tab-repetition")
    # One KPI row that leads with a count, and no price anywhere.
    assert has_element?(view, "#repeats-runs", "1")
    assert has_element?(view, "#repeats-tokens")
    refute has_element?(view, "#debt-candidate-spend")
    refute render(view) =~ "$"

    # The cancelled stream and its resend are the one repeat group.
    assert has_element?(view, "#recurrence-bars")
    assert has_element?(view, "#recurrence-method", "exact repeat")
    assert has_element?(view, "#recurrence-total", "top 1 of 1")
    assert has_element?(view, "#recurrence-method-rules", "How repeats are found")

    assert has_element?(
             view,
             ~s(#recurrence-report [role=columnheader]),
             "Billed tokens in repeats"
           )

    assert has_element?(view, ~s(#recurrence-report .masu-body .masu-row), "unattributed")
    # The match method is a category, not an outcome: a neutral chip.
    assert has_element?(view, "#clusters-method.badge-ghost", "approximate")
    refute has_element?(view, "#clusters-method.badge-warning")

    # One cluster: five identical summaries, by the word-overlap fold because
    # no embedder has run.
    assert has_element?(view, "#clusters-bars")

    assert has_element?(
             view,
             ~s(#insight-clusters .masu-body .masu-row),
             "fixed the flaky login test"
           )

    assert has_element?(view, ~s(#insight-clusters .masu-body .masu-row), "word-overlap cluster")
  end

  test "work done twice reads the tool-call report, loops apart from fan-out", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
    render_async(view, @async_timeout)

    assert has_element?(view, "#twice-method", "byte-identical call")
    assert has_element?(view, "#twice-loops", "Loops")
    assert has_element?(view, "#twice-fan_out", "Fan-out")
    assert has_element?(view, "#twice-loops", "byte-identical call")
  end

  test "work done twice exposes call evidence and links to the matching conversation", %{
    content_snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)
    # Supply two equal stored call signatures across the corpus's sibling
    # agents; this report reads metadata and retains no call payload.
    calls = Repo.all(from(t in ToolCall)) |> Enum.uniq_by(& &1.agent_id) |> Enum.take(2)
    assert length(calls) == 2
    hashes = Enum.map(calls, & &1.use_block_hash)

    Repo.update_all(from(c in ContentBlock, where: c.hash in ^hashes),
      set: [call_sha256: :crypto.hash(:sha256, "same-read")]
    )

    {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
    render_async(view, @async_timeout)
    twice = :sys.get_state(view.pid).socket.assigns.twice
    [call | _] = twice.examples.fan_out
    href = IxwayWeb.Drill.to({:session, call.session_id, call: call.id}, %{via: :debt})
    assert has_element?(view, "#twice-evidence-fan_out summary", "inspect")
    assert has_element?(view, ~s(#twice-calls-fan_out a[href="#{href}"]))
  end

  test "recurrence renders without a single label — it is deterministic", %{
    content_snapshot: snapshot,
    conn: conn
  } do
    Application.delete_env(:ixway, Extract)
    TreeSnapshot.restore(snapshot)

    {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
    render_async(view, @async_timeout)

    assert has_element?(view, "#recurrence-report .masu-body .masu-row")
  end

  test "the repeated-task table sorts from its header", %{content_snapshot: snapshot, conn: conn} do
    seed_and_label(snapshot)

    {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
    render_async(view, @async_timeout)

    assert has_element?(
             view,
             ~s(#recurrence-report [role=columnheader][aria-sort="descending"]),
             "Repeats"
           )

    # The measure that picks the top rows is a server-side choice.
    view |> element("#recurrence-sort-tokens") |> render_click()
    assert has_element?(view, ~s(#recurrence-sort-tokens[aria-pressed="true"]))
    assert has_element?(view, ~s(#recurrence-sort-repeats[aria-pressed="false"]))

    Masu.Test.sort(view, IxwayWeb.GridHelpers.grid_id(view, "recurrence-report"), {"task", :asc})

    assert Masu.Test.view(view, IxwayWeb.GridHelpers.grid_id(view, "recurrence-report"))["sort"] ==
             "task"
  end

  test "the page narrows by its URL and says so", %{content_snapshot: snapshot, conn: conn} do
    seed_and_label(snapshot)

    {:ok, view, _html} =
      live(conn, ~p"/inference-debt?method=repeats&activity=implement&window=all")

    render_async(view, @async_timeout)

    assert has_element?(view, "#filter-chip-activity-implement")
    refute has_element?(view, ~s(#recurrence-report .masu-body .masu-row))
    assert has_element?(view, "#recurrence-empty")
  end

  describe "one page, two methods" do
    test "the old address redirects to Repeats, keeping its query and its week", %{conn: conn} do
      for {old, new} <- [
            {"/efficiency/repetition", "/inference-debt?method=repeats&window=week"},
            {"/efficiency/repetition?window=day&activity=implement",
             "/inference-debt?activity=implement&method=repeats&window=day"},
            {"/efficiency/repetition?via=waste&window=month",
             "/inference-debt?method=repeats&via=waste&window=month"}
          ] do
        assert conn |> get(old) |> redirected_to() == new, old
      end

      {:ok, view, _html} = live(conn, "/inference-debt?method=repeats&window=week")
      render_async(view, @async_timeout)
      assert has_element?(view, "#filter-window-week[checked]")
      assert has_element?(view, "#repeated-tasks, #recurrence-loading")
    end

    test "an anonymous visitor is sent to log in, not through the redirect" do
      conn = Phoenix.ConnTest.build_conn()
      assert conn |> get("/efficiency/repetition") |> redirected_to() == "/users/log-in"
    end

    test "the switch keeps the window and what both methods read, and is the URL", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/inference-debt?window=week&model=m1&backend=b1")
      render_async(view, @async_timeout)

      assert has_element?(view, ~s(#debt-method-candidates[aria-current="page"]))
      # `backend` is not a Repeats dimension, so it stays behind.
      assert has_element?(
               view,
               ~s(#debt-method-repeats[href="/inference-debt?method=repeats&model=m1&window=week"])
             )

      view |> element("#debt-method-repeats") |> render_click()
      assert_patch(view, "/inference-debt?method=repeats&model=m1&window=week")
      render_async(view, @async_timeout)
      assert has_element?(view, "#repeated-tasks")
      assert has_element?(view, "#filter-window-week[checked]")

      # A filter change stays on the method.
      view |> form("#debt-filters", %{"window" => "month"}) |> render_change()
      assert assert_patch(view) =~ "method=repeats"

      view |> element("#debt-method-candidates") |> render_click()
      assert assert_patch(view) =~ ~r{^/inference-debt\?}
      render_async(view, @async_timeout)
      assert has_element?(view, "#debt-candidate-spend")
      refute has_element?(view, "#repeated-tasks")
    end

    test "a saved view keeps the method and the window" do
      page = IxwayWeb.SavedViews.page_for(IxwayWeb.InferenceDebtLive)
      assert page.id == :debt
      refute IxwayWeb.SavedViews.page(:repetition)

      assert IxwayWeb.SavedViews.params(page, %{"method" => "repeats", "window" => "week"}) ==
               %{"method" => "repeats", "window" => "week"}

      # The default window is written out, so the view does not move with it.
      assert IxwayWeb.SavedViews.params(page, %{"method" => "repeats"}) ==
               %{"method" => "repeats", "window" => "month"}
    end

    test "the Efficiency group has one Recurring work tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats")

      assert has_element?(view, "#page-tab-debt", "Recurring work")
      refute has_element?(view, "#page-tab-repetition")
      refute has_element?(view, ~s(#nav-sidebar a[href^="/efficiency/repetition"]))
    end

    test "a drill naming the retired Repetition lands on Repeats", %{conn: conn} do
      href =
        IxwayWeb.Drill.to({:repetition, Filter.new(:requests)}, %{window: :week, via: :waste})

      assert String.starts_with?(href, "/inference-debt?method=repeats&")
      assert href =~ "via=waste"

      {:ok, view, _html} = live(conn, href)
      render_async(view, @async_timeout)
      assert has_element?(view, ~s(#debt-method-repeats[aria-current="page"]))
      assert has_element?(view, "#scope-via", "Waste")
    end
  end

  describe "drills" do
    setup %{content_snapshot: snapshot} do
      seed_and_label(snapshot)

      [first | _rest] = Insights.turns(Filter.new(:turns))

      Repo.update_all(
        from(ti in TurnInsight, where: ti.id == type(^first.turn_insight_id, Ecto.UUID)),
        set: [activity: "implement", keywords: ["nowhere"], summary: "wrote the release notes"]
      )

      [fix | _rest] = Insights.turns(Filter.put(Filter.new(:turns), {:activity, :eq, "fix"}))

      %{implement: first, fix: fix}
    end

    # `/turns` admits an org-wide reader only.
    test "a reader Turns refuses sees the tasks and clusters without a Turns link", %{
      conn: conn
    } do
      leader =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "leader",
          people_read: true,
          content_read: false,
          export_aggregate: true
        })

      {:ok, view, _html} =
        live(log_in_user(conn, leader), ~p"/inference-debt?method=repeats&window=all")

      render_async(view, @async_timeout)

      assert has_element?(view, "#insight-clusters-row-0")
      assert has_element?(view, "#recurrence-bars")
      refute has_element?(view, ~s(a[href^="/turns"]))
    end

    defp follow(view, selector, conn) do
      {:error, {:live_redirect, %{to: to}}} = view |> element(selector) |> render_click()
      {:ok, target, _html} = live(conn, to)
      {to, target}
    end

    test "a Jaccard cluster opens its members by id", %{
      conn: conn,
      implement: implement,
      fix: fix
    } do
      {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
      render_async(view, @async_timeout)

      # The relabeled turn shares no words with the rest, so it clusters
      # alone; cluster 0 is the rest.
      assert has_element?(view, "#insight-clusters-row-0 a")

      {to, target} = follow(view, "#insight-clusters-row-0 a", conn)
      assert String.starts_with?(to, "/turns?id[]=")
      assert has_element?(target, "#filter-chip-id-#{fix.turn_id}")
      assert has_element?(target, ".masu-row:has(#turns-table-row-#{fix.turn_id})")
      refute has_element?(target, ".masu-row:has(#turns-table-row-#{implement.turn_id})")
    end

    test "a repeated task opens the turns that opened with its text", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
      render_async(view, @async_timeout)

      [group] = Insights.recurrence_groups()
      hex = Base.encode16(group.text_sha256, case: :lower)
      row = "recurrence-report-row-#{String.slice(hex, 0, 12)}"
      href = "/turns?recurrence=#{hex}&via=debt&window=all"

      assert has_element?(view, ~s(##{row} a[href="#{href}"]))

      {_to, target} = follow(view, "##{row} a", conn)
      assert has_element?(target, "#filter-chip-recurrence-#{hex}")

      for turn_id <- group.turn_ids,
          do: assert(has_element?(target, ".masu-row:has(#turns-table-row-#{turn_id})"))

      [outside | _rest] =
        Filter.new(:turns) |> Insights.turns() |> Enum.reject(&(&1.turn_id in group.turn_ids))

      refute has_element?(target, ".masu-row:has(#turns-table-row-#{outside.turn_id})")
    end
  end

  # A repeated call opens its session and request only where those pages
  # admit the reader.
  describe "work done twice links" do
    defp twice_view(conn, snapshot) do
      TreeSnapshot.restore(snapshot)
      calls = Repo.all(from(t in ToolCall)) |> Enum.uniq_by(& &1.agent_id) |> Enum.take(2)
      hashes = Enum.map(calls, & &1.use_block_hash)

      Repo.update_all(from(c in ContentBlock, where: c.hash in ^hashes),
        set: [call_sha256: :crypto.hash(:sha256, "same-read")]
      )

      {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=all")
      render_async(view, @async_timeout)
      view
    end

    test "a finance reader with people access reads the calls with no session or request link their pages refuse",
         %{
           content_snapshot: snapshot,
           conn: conn
         } do
      reader =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: true,
          content_read: false,
          export_aggregate: false
        })

      view = twice_view(log_in_user(conn, reader), snapshot)

      assert has_element?(view, "#twice-calls-fan_out [role=gridcell]")
      refute has_element?(view, ~s(#twice-calls-fan_out a[href^="/sessions/"]))
      refute has_element?(view, ~s(#twice-calls-fan_out a[href^="/requests/"]))
    end

    test "an org-wide reader opens both", %{content_snapshot: snapshot, conn: conn} do
      view = twice_view(conn, snapshot)

      assert has_element?(view, ~s(#twice-calls-fan_out a[href^="/sessions/"]))
      assert has_element?(view, ~s(#twice-calls-fan_out a[href^="/requests/"]))
    end
  end
end
