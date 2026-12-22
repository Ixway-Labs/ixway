defmodule IxwayWeb.CompositionLiveTest do
  @moduledoc """
  The cross-session composition page: one breakdown, several projections,
  and the drill-downs that make it a destination.

  Seeded from `Ixway.TreeCorpus` for the standing reason — a hand-written
  envelope produces one bucket and every structural assertion passes
  vacuously. The corpus timestamps are fixed (2026-08-03), so every test
  opens the page with `?window=all` rather than depending on today's
  distance from the corpus.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{CallSelection, Eligibility, Insights, TurnInsight, Worker}
  alias Ixway.Operator.Settings
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.TreeSnapshot

  alias IxwayWeb.Drill

  setup_all do
    %{
      content_snapshot: TreeSnapshot.build(store_content: true),
      metadata_snapshot: TreeSnapshot.build()
    }
  end

  setup :register_and_log_in_user

  # The page reads off the mount in a task; `render_async/1` waits for it.
  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "empty window shows the empty state, not a zeroed table", %{conn: conn} do
    view = open(conn, ~p"/agents/composition")

    assert has_element?(view, "#composition-empty")
    refute has_element?(view, "#composition-buckets")
  end

  test "the page frame renders at once and the panels hold skeletons until the read lands", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)

    {:ok, view, html} = live(conn, ~p"/agents/composition?window=all")

    # The first render is the static one, taken before any read has run.
    assert html =~ ~s(id="composition-filters")
    assert html =~ ~s(id="composition-refresh")
    assert html =~ ~s(id="composition-loading")
    refute html =~ ~s(id="composition-buckets")
    refute html =~ ~s(id="composition-empty")

    render_async(view)

    refute has_element?(view, "#composition-loading")
    assert has_element?(view, "#composition-buckets")
  end

  test "one KPI row leads with the token tile", %{metadata_snapshot: snapshot, conn: conn} do
    TreeSnapshot.restore(snapshot)
    view = open(conn, ~p"/agents/composition?window=all")

    assert has_element?(view, "#composition-figures #composition-tokens")
    assert has_element?(view, "#composition-figures #composition-spend")
    assert has_element?(view, "#composition-figures #composition-tool-count")
    assert has_element?(view, "#composition-figures #composition-agent-count")
    assert has_element?(view, "#composition-buckets-viz")
    assert has_element?(view, "#composition-agent-kinds-viz")
    assert has_element?(view, "#composition-tool-tokens-viz")
  end

  test "the bucket table sorts by tokens both ways and the heading carries scope and Ask", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)
    view = open(conn, ~p"/agents/composition?window=all")

    assert has_element?(view, "p.page-scope", "All")
    assert has_element?(view, "[data-page-ask-context]")

    grid = fn -> IxwayWeb.GridHelpers.grid_id(view, "composition-buckets") end
    tokens = fn -> Masu.Test.ids(view, grid.()) end

    Masu.Test.sort(view, grid.(), {"tokens", :desc})
    descending = tokens.()
    Masu.Test.sort(view, grid.(), {"tokens", :asc})
    ascending = tokens.()

    assert length(descending) > 1
    assert ascending == Enum.reverse(descending)
  end

  test "a read for an earlier scope does not overwrite a newer one", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)

    {:ok, view, _html} = live(conn, ~p"/agents/composition?window=all")
    render_patch(view, ~p"/agents/composition?key=nobody&window=all")
    render_async(view, 5_000)

    assert has_element?(view, "#composition-empty")
    refute has_element?(view, "#composition-buckets")
  end

  test "a window the page never offered is an ignored chip, and the default stands", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    # A window name is client input. The old page's `String.to_existing_atom/1`
    # raised on an unknown one and *admitted* any known atom; the codec never
    # raises, parks it as ignored, and keeps the default week.
    TreeSnapshot.restore(snapshot)

    view = open(conn, ~p"/agents/composition?window=no-such-window")

    assert has_element?(view, "#filter-ignored-window", "ignored window=no-such-window")
    assert has_element?(view, "#filter-window-week[checked]")
    assert has_element?(view, "#composition-empty")
  end

  test "provider tier drills show distinct exact evidence and retain bucket scope through filter edits",
       %{metadata_snapshot: snapshot, conn: conn} do
    TreeSnapshot.restore(snapshot)

    [included, excluded | _] =
      Repo.all(
        from(a in "token_attributions",
          where: a.tokens > 0 and is_nil(a.superseded_by),
          distinct: true,
          select: type(a.gateway_request_id, Ecto.UUID)
        )
      )

    Repo.update_all("gateway_requests", set: [request_class: "main"])

    Repo.update_all(
      from(r in "gateway_requests", where: type(r.id, Ecto.UUID) in ^[included, excluded]),
      set: [
        usage: %{
          "input_tokens" => 130,
          "output_tokens" => 20,
          "cache_read_tokens" => 100,
          "input_includes_cached" => true
        },
        total_input_tokens: 130,
        cost_line_items: [
          %{"usage_type" => "input", "tokens" => 30, "usd" => "0.003"},
          %{"usage_type" => "output", "tokens" => 20, "usd" => "0.004"},
          %{"usage_type" => "cache_read", "tokens" => 100, "usd" => "0.001"}
        ]
      ]
    )

    Repo.update_all(from(r in "gateway_requests", where: type(r.id, Ecto.UUID) == ^included),
      set: [request_class: "utility"]
    )

    for {tier, tokens} <- [
          {"input", "130"},
          {"uncached_input", "30"},
          {"cache_read", "100"},
          {"output", "20"}
        ] do
      view =
        open(conn, ~p"/agents/composition?#{[window: "all", bucket: "utility", usage: tier]}")

      assert has_element?(view, "#composition-usage-detail")
      assert has_element?(view, "#usage-request-#{included} td:nth-child(4)", tokens)
      assert has_element?(view, "#usage-request-#{included} td:last-child", "Metered and priced")
      assert has_element?(view, "#usage-request-#{included} td:nth-child(2)[title]", "Aug")
      refute has_element?(view, "#usage-request-#{excluded}")
      assert has_element?(view, "#usage-request-#{included} a[href*='/requests/#{included}']")
    end

    Repo.update_all(from(r in "gateway_requests", where: type(r.id, Ecto.UUID) == ^included),
      set: [
        cost_line_items: [%{"usage_type" => "cache_read", "tokens" => 25, "usd" => "0.00025"}]
      ]
    )

    partial = open(conn, ~p"/agents/composition?usage=cache_read&bucket=utility&window=all")
    assert has_element?(partial, "#usage-request-#{included} td:last-child", "Partially priced")

    Repo.update_all(from(r in "gateway_requests", where: type(r.id, Ecto.UUID) == ^included),
      set: [cost_line_items: nil]
    )

    # A link from before the tiers were split still lands on cache reads.
    unknown = open(conn, ~p"/agents/composition?usage=cached&bucket=utility&window=all")
    assert has_element?(unknown, "#usage-request-#{included} td:last-child", "Unknown price")
    source = open(conn, ~p"/agents/composition?usage=input&bucket=utility&window=all")

    {:error, {:live_redirect, %{to: target}}} =
      source
      |> element("#usage-open-cache_read")
      |> render_click()

    assert target =~ "usage=cache_read"
    assert target =~ "bucket=utility"
    assert target =~ "#composition-usage-detail"
    view = open(conn, target)

    assert has_element?(
             view,
             "#composition-usage-detail-panel[phx-mounted*='composition-usage-detail-start']"
           )

    assert has_element?(view, "#composition-usage-detail-start[tabindex='-1']")
    assert has_element?(view, "#usage-request-#{included} td:nth-child(4)", "100")

    view
    |> form("#composition-filters", %{"bucket" => ["tool_results"]})
    |> render_change()

    path = assert_patch(view)
    assert path =~ "usage=cache_read"
    render_async(view, 5_000)
    refute has_element?(view, "#usage-request-#{included}")
    view |> element("#usage-detail-close") |> render_click()
    closed = assert_patch(view)
    refute closed =~ "usage="
    assert closed =~ "tool_results"
    render_async(view, 5_000)
    refute has_element?(view, "#composition-usage-detail")
  end

  test "renders the projections from one breakdown", %{metadata_snapshot: snapshot, conn: conn} do
    TreeSnapshot.restore(snapshot)

    view = open(conn, ~p"/agents/composition?window=all")

    refute has_element?(view, "#composition-flame")
    assert has_element?(view, "#composition-usage-tokens")
    assert has_element?(view, "#composition-usage", "Input")
    assert has_element?(view, "#composition-usage", "Uncached input")
    assert has_element?(view, "#composition-usage", "Cache read")
    assert has_element?(view, "#composition-usage", "Cache write")
    assert has_element?(view, "#composition-usage", "Output")
    refute has_element?(view, "#composition-usage", "Cached")
    # One tier bar of the four additive parts: Input is their sum, not a fifth segment.
    assert has_element?(view, "#composition-usage-tokens [data-tier='uncached_input']")
    assert has_element?(view, "#composition-usage-tokens [data-tier='output']")
    refute has_element?(view, "#composition-usage-tokens [data-tier='input']")
    refute has_element?(view, "#composition-usage-cost svg a[aria-label^='Input']")
    assert has_element?(view, "#composition-buckets")
    assert has_element?(view, "#composition-buckets-row-tool_defs")

    # The agent split: the corpus has a main loop, a subagent, and
    # out-of-thread attributions, and each is a row rather than a blend.
    assert has_element?(view, "#composition-agents-row-main")
    assert has_element?(view, "#composition-agents-row-subagent")
    assert has_element?(view, "#composition-agents-row-outside-any-thread")

    # The tool breakdown proves the tool_calls naming join fired: a
    # tool_result block carries no name of its own.
    assert has_element?(view, "#composition-tools td", "Bash")
  end

  test "a tool row expands into the sessions behind it", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    session_id = TreeSnapshot.restore(snapshot)

    view = open(conn, ~p"/agents/composition?window=all")

    refute has_element?(view, ~s([id^="composition-tool-"][id*="-session-"]))

    view |> element("#composition-tools tr", "Bash") |> render_click()

    # The corpus's Bash tokens sat in exactly one session, linked.
    assert has_element?(
             view,
             ~s(tr[id$="-session-#{session_id}"] a[href="/sessions/#{session_id}?via=composition"])
           )

    # A second click folds it back.
    view |> element("#composition-tools tr", "Bash") |> render_click()
    refute has_element?(view, ~s([id^="composition-tool-"][id*="-session-"]))
  end

  test "?model= scopes the page and says so", %{metadata_snapshot: snapshot, conn: conn} do
    TreeSnapshot.restore(snapshot)

    model =
      Repo.one!(
        from r in "gateway_requests",
          where: not is_nil(r.attribution_budget),
          limit: 1,
          select: r.resolved_model
      )

    view = open(conn, ~p"/agents/composition?#{[model: model, window: :all]}")

    assert has_element?(view, "#filter-chip-model-#{slug(model)}", "Model: #{model}")
    assert has_element?(view, "#composition-buckets")

    # A model nothing resolved to is an honest empty page, still scoped.
    view = open(conn, ~p"/agents/composition?model=no-such-model&window=all")

    assert has_element?(view, "#filter-chip-model-no-such-model", "Model: no-such-model")
    assert has_element?(view, "#composition-empty")

    # The chip's ✕ patches the URL without it and keeps the window.
    view |> element("#filter-chip-model-no-such-model-remove") |> render_click()
    assert_patch(view, "/agents/composition?window=all")
    render_async(view)
    refute has_element?(view, "#filter-chip-model-no-such-model")
    assert has_element?(view, "#composition-buckets")
  end

  describe "the skill and workflow split" do
    setup %{metadata_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)
      # The corpus spawns a typed subagent, which derivation attributes; these
      # tests set attribution themselves, so they start from none.
      Repo.update_all(Ixway.Observe.ToolCall,
        set: [
          attributed_kind: nil,
          attributed_name: nil,
          attributed_source: nil,
          attributed_confidence: nil
        ]
      )

      %{session_id: session_id}
    end

    test "is hidden while nothing ran under a skill", %{conn: conn} do
      view = open(conn, ~p"/agents/composition?window=all")

      assert has_element?(view, "#composition-agents")
      refute has_element?(view, "#composition-invocations-panel")
    end

    test "names each skill, keeps a remainder row, and sums to the page's total", %{conn: conn} do
      Repo.update_all(
        from(t in Ixway.Observe.ToolCall, where: t.tool_name == "Bash"),
        set: [
          attributed_kind: "skill",
          attributed_name: "line-stats",
          attributed_source: "turn",
          attributed_confidence: "medium"
        ]
      )

      view = open(conn, ~p"/agents/composition?window=all")

      assert has_element?(view, "#composition-invocations-panel", "Tokens by skill")
      assert has_element?(view, "#composition-skills-rows", "line-stats")

      # The one pointer drills to the skill's own page on the Skills tab.
      assert has_element?(
               view,
               ~s(#composition-skills-rows a[href^="/agents/skills/line-stats"])
             )

      assert has_element?(view, ~s(#composition-skills-link[href^="/agents/skills"]))

      assigns = :sys.get_state(view.pid).socket.assigns

      assert assigns.by_invocation |> Enum.map(& &1.tokens) |> Enum.sum() ==
               assigns.breakdown.total
    end
  end

  describe "the filter is the URL" do
    setup %{metadata_snapshot: snapshot} do
      %{session_id: TreeSnapshot.restore(snapshot)}
    end

    test "a key narrows the breakdown and a stranger's key empties it", %{conn: conn} do
      key = Repo.one!(from k in Ixway.Gateway.Key, select: k.name)

      view = open(conn, ~p"/agents/composition?#{[key: key, window: :all]}")
      assert has_element?(view, "#filter-chip-key-#{slug(key)}", "Key: #{key}")
      assert has_element?(view, "#composition-buckets")

      view = open(conn, ~p"/agents/composition?key=nobody&window=all")
      assert has_element?(view, "#composition-empty")
    end

    test "a bucket narrows to that bucket, and the agent split still conserves", %{conn: conn} do
      view = open(conn, ~p"/agents/composition?bucket=tool_defs&window=all")

      assert has_element?(view, "#filter-chip-bucket-tool_defs", "Bucket: tool definitions")
      assert has_element?(view, "#composition-buckets-row-tool_defs")
      refute has_element?(view, "#composition-buckets-row-tool_results")

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.breakdown.total > 0

      assert assigns.by_agent |> Enum.map(& &1.tokens) |> Enum.sum() ==
               assigns.breakdown.total
    end

    test "a change in the bar patches the URL and keeps the focused tool", %{conn: conn} do
      view = open(conn, ~p"/agents/composition?tool=Bash&window=all")

      view |> form("#composition-filters", %{"bucket" => ["tool_results"]}) |> render_change()
      path = assert_patch(view)
      render_async(view)

      assert path =~ "bucket"
      assert path =~ "tool=Bash"
      assert has_element?(view, "#composition-tool-focus", "Tool: Bash")
      assert has_element?(view, "#filter-chip-bucket-tool_results")
    end

    test "a dimension the page cannot apply is an ignored chip, never a silent slice", %{
      conn: conn
    } do
      view = open(conn, ~p"/agents/composition?colour=red&status=ok&window=all")

      assert has_element?(view, "#filter-ignored-colour", "ignored colour=red")
      assert has_element?(view, "#filter-ignored-status", "ignored status=ok")
      assert has_element?(view, "#composition-buckets")
    end

    test "the overview's model row still lands here, with its way back", %{conn: conn} do
      model =
        Repo.one!(
          from r in "gateway_requests",
            where: not is_nil(r.attribution_budget),
            limit: 1,
            select: r.resolved_model
        )

      filter = Filter.put(Filter.new(:requests), {:model, :eq, model})
      href = Drill.to({:composition, filter}, %{window: :all, via: :overview})

      view = open(conn, href)

      assert has_element?(view, "#filter-chip-model-#{slug(model)}")
      assert has_element?(view, ~s(#scope-via[href="/organization?window=all"]), "Overview")
      assert has_element?(view, "#composition-buckets")
    end
  end

  defp slug(value), do: String.replace(value, ~r/[^A-Za-z0-9_-]+/, "_")

  # ADR-0064 §2.6: a bucket row is a chip of this page — its name patches
  # the scope to that bucket and, clicked again, takes it off.
  test "a bucket row re-filters the page in place, and again takes the chip off", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)

    view = open(conn, ~p"/agents/composition?window=all")
    assert has_element?(view, "#composition-buckets-row-tool_results")

    view |> element("#composition-buckets-row-tool_defs a") |> render_click()
    path = assert_patch(view)
    render_async(view)

    assert path =~ "bucket"
    assert has_element?(view, "#filter-chip-bucket-tool_defs", "Bucket: tool definitions")
    assert has_element?(view, "#composition-buckets-row-tool_defs")
    refute has_element?(view, "#composition-buckets-row-tool_results")

    view |> element("#composition-buckets-row-tool_defs a") |> render_click()
    assert_patch(view, "/agents/composition?window=all")
    render_async(view)
    refute has_element?(view, "#filter-chip-bucket-tool_defs")
    assert has_element?(view, "#composition-buckets-row-tool_results")
  end

  test "bucket drills preserve a slash model, origin and window without double encoding", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)
    model = "ixway-demo/efficient-v2"
    Repo.update_all("gateway_requests", set: [resolved_model: model])
    view = open(conn, ~p"/agents/composition?#{[model: model, via: :overview, window: :all]}")

    href =
      view
      |> element("#composition-buckets-row-tool_defs a")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a")
      |> LazyHTML.attribute("href")
      |> List.first()

    refute href =~ "%252F"

    assert Plug.Conn.Query.decode(URI.parse(href).query) == %{
             "bucket" => ["tool_defs"],
             "model" => model,
             "via" => "overview",
             "window" => "all"
           }

    view |> element("#composition-buckets-row-tool_defs a") |> render_click()
    assert_patch(view, href)
    render_async(view, 5_000)
    assert has_element?(view, "#filter-chip-model-#{slug(model)}")
    assert has_element?(view, "#composition-buckets-row-tool_defs")
  end

  test "a tool row's name focuses that tool, keeping the window", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)

    view = open(conn, ~p"/agents/composition?#{[window: :all]}")
    refute has_element?(view, "#composition-tool-focus")

    # The row's click is the expand; the name is the `?tool=` landing this
    # page already answers to, as a same-view patch.
    assert has_element?(
             view,
             ~s(#composition-tool-0-focus[href="/agents/composition?tool=Bash&window=all"])
           )

    view |> element("#composition-tool-0-focus") |> render_click()

    assert_patch(view, "/agents/composition?tool=Bash&window=all")
    render_async(view)
    assert has_element?(view, "#composition-tool-focus", "Tool: Bash")
    assert has_element?(view, "#filter-window-all[checked]")
  end

  test "?tool= lands on the focused detail, whole and clearable", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    session_id = TreeSnapshot.restore(snapshot)

    view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

    assert has_element?(view, "#composition-tool-focus")
    assert has_element?(view, "#composition-tool-focus", "Tool: Bash")

    # The summary restates the tool's place in the whole, and the sessions
    # table links each conversation — landing here answers "why is this so
    # big" without another click.
    assert has_element?(view, "#tool-focus-summary")

    assert has_element?(
             view,
             ~s(#tool-focus-sessions a[href="/sessions/#{session_id}?via=composition"])
           )

    view |> element("#tool-focus-clear") |> render_click()
    refute has_element?(view, "#composition-tool-focus")

    # A tool with nothing in scope is an honest note, not an invisible panel.
    view = open(conn, ~p"/agents/composition?#{[tool: "NoSuchTool", window: :all]}")
    assert has_element?(view, "#composition-tool-focus", "No attributed tokens")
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

  describe "the focused tool's insight rows" do
    setup do
      original = Application.get_env(:ixway, Extract)
      # The assertion below counts "the sampled tier's labeled Bash calls", so
      # it asks for that tier rather than the `all` default (ADR-0077).
      Application.put_env(:ixway, Extract, backend: ExtractStubBackend, call_policy: "sampled")

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Extract, original),
          else: Application.delete_env(:ixway, Extract)
      end)

      :ok
    end

    test "a reader without content access gets no call summaries, and no people filter", %{
      content_snapshot: snapshot,
      conn: conn
    } do
      session_id = seed_and_label(snapshot)

      finance =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: false,
          content_read: false,
          export_content: false
        })

      conn = log_in_user(conn, finance)
      view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      assert has_element?(view, "#tool-focus-sessions")
      refute has_element?(view, "#composition-call-intents")
      refute has_element?(view, "#composition-call-intents-empty")
      assert has_element?(view, "#composition-call-intents-hidden")
      refute render(view) =~ "What the largest labeled calls were doing"

      # A person or repository dimension named in the URL is refused, not applied.
      {:ok, _view, html} =
        live(conn, ~p"/agents/composition?#{[principal: Ecto.UUID.generate(), window: :all]}")

      refute html =~ ~s(name="principal[]")
      assert session_id
    end

    test "a content reader gets no call summaries while query.prose_visible is off", %{
      content_snapshot: snapshot,
      conn: conn
    } do
      seed_and_label(snapshot)

      {:ok, _} =
        Settings.put("query.prose_visible", false, nil, "composition-test")

      on_exit(fn ->
        Settings.put("query.prose_visible", true, nil, "composition-test")
      end)

      view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      refute has_element?(view, "#composition-call-intents")
      assert has_element?(view, "#composition-call-intents-hidden")
    end

    # An aggregate reader who is not org-wide opens only sessions wholly their
    # own (finance has no leader reach), and `/turns` admits an org-wide
    # reader only.
    test "a reader the session and Turns pages refuse gets the rows without their links", %{
      content_snapshot: snapshot,
      conn: conn
    } do
      seed_and_label(snapshot)

      finance =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: true,
          export_aggregate: true
        })

      view =
        open(log_in_user(conn, finance), ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      assert has_element?(view, "#tool-focus-sessions")
      assert has_element?(view, "#composition-activity-split-row-fix")
      refute has_element?(view, ~s(a[href^="/sessions/"]))
      refute has_element?(view, ~s(a[href^="/turns"]))
    end

    # An org-wide leader reaches every session, so its links return;
    # `/turns` stays closed to them.
    test "a leader gets the session links but not Turns", %{
      content_snapshot: snapshot,
      conn: conn
    } do
      seed_and_label(snapshot)

      leader =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "leader",
          people_read: true,
          content_read: true,
          export_aggregate: true
        })

      view =
        open(log_in_user(conn, leader), ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      assert has_element?(view, "#tool-focus-sessions")
      assert has_element?(view, ~s(a[href^="/sessions/"]))
      refute has_element?(view, ~s(a[href^="/turns"]))
    end

    test "labeled call intents render on the focused tool, largest first", %{
      content_snapshot: snapshot,
      conn: conn
    } do
      session_id = seed_and_label(snapshot)

      view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      assert has_element?(view, "#composition-call-intents")
      refute has_element?(view, "#composition-call-intents-empty")

      # Exactly the sampled tier's labeled Bash calls, each a session link.
      selected = Enum.filter(CallSelection.selected_calls(), &(&1.tool_name == "Bash"))
      # Three calls are selected; the third is the Agent spawn, listed under
      # its own tool.
      assert length(CallSelection.selected_calls()) == 3
      assert length(selected) == 2

      for call <- selected do
        assert has_element?(
                 view,
                 ".masu-row:has(#composition-call-intents-row-#{call.id})",
                 "listed the failing tests"
               )

        # The turn this call sat in, on the session's timeline, with the
        # call's own detail open — not the session's flame graph (ADR-0064).
        turn_id =
          Repo.one!(
            from t in Ixway.Observe.ToolCall,
              join: m in Ixway.Observe.Message,
              on: m.id == t.use_message_id,
              where: t.id == type(^call.id, :binary_id),
              select: type(m.turn_id, Ecto.UUID)
          )

        assert turn_id, "the labeled call sits in no turn — the drill below is vacuous"

        href =
          Drill.to(
            {:session, session_id, turn: turn_id, call: call.id},
            %{via: :composition}
          )

        assert href =~ "view=timeline"
        assert href =~ "turn=#{turn_id}"

        assert has_element?(
                 view,
                 ~s(#composition-call-intents-row-#{call.id} a[data-row-link][href="#{href}"])
               )
      end

      # Exactly two rows — the sampled tier's Bash calls; nothing beyond it is invented.
      assert view
             |> render()
             |> (&Regex.scan(~r/id="composition-call-intents-row-/, &1)).()
             |> length() == 2

      # Following one lands on a page that has that row.
      call = hd(selected)

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#composition-call-intents-row-#{call.id} a") |> render_click()

      {:ok, session, _html} = live(conn, to)
      assert has_element?(session, "#tool-call-#{call.id}")
      # Landed on the turn, with the call's own detail already open.
      assert has_element?(session, "#call-detail-#{call.id}")
      assert has_element?(session, ~s(li[id^="turn-insight-"][aria-current="true"]))
    end

    test "the activity split renders with its muted unlabeled coverage row", %{
      content_snapshot: snapshot,
      conn: conn
    } do
      seed_and_label(snapshot)

      view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      assert has_element?(view, "#composition-activity-split")
      assert has_element?(view, "#composition-activity-split-row-fix")

      assert view
             |> element(".masu-row:has(#composition-activity-split-row-unlabeled)")
             |> render() =~ "text-base-content/60"
    end

    # ADR-0064 §2.6: an activity row is the turns that called the tool while
    # doing that, on `/turns` under this scope; the unlabeled row has no turn
    # to land on.
    test "an activity row opens the turns behind it, and the unlabeled row is inert",
         %{content_snapshot: snapshot, conn: conn} do
      seed_and_label(snapshot)

      # One labeled turn moved to another activity, so the landing has a
      # row to leave behind.
      [first | _rest] = Insights.turns(Filter.new(:turns))

      Repo.update_all(
        from(ti in TurnInsight, where: ti.id == type(^first.turn_insight_id, Ecto.UUID)),
        set: [activity: "implement"]
      )

      view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      href =
        Drill.to(
          {:turns,
           Filter.new(:turns)
           |> Filter.put({:tool, :eq, "Bash"})
           |> Filter.put({:activity, :eq, "fix"})},
          %{window: :all, via: :composition}
        )

      assert has_element?(
               view,
               ~s(#composition-activity-split-row-fix a[data-row-link][href="#{href}"])
             )

      assert has_element?(view, "#composition-activity-split-row-unlabeled")
      refute has_element?(view, "#composition-activity-split-row-unlabeled a")

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#composition-activity-split-row-fix a") |> render_click()

      {:ok, turns, _html} = live(conn, to)
      assert has_element?(turns, "#filter-chip-activity-fix", "Activity: Fix")
      assert has_element?(turns, "#filter-chip-tool-Bash", "Tool: Bash")

      assert has_element?(
               turns,
               ~s(#scope-via[href="/agents/composition?window=all"]),
               "Composition"
             )

      assert has_element?(turns, "#turns-table .masu-body .masu-row")
      refute has_element?(turns, "#turn-#{first.turn_id}")
    end

    test "a focused but unlabeled tool says where labels come from", %{
      content_snapshot: snapshot,
      conn: conn
    } do
      TreeSnapshot.restore(snapshot)

      view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      refute has_element?(view, "#composition-call-intents")
      # This describe asks for sampled coverage, so the reason is the policy,
      # and the step is the setting that changes it.
      assert has_element?(view, "#composition-call-intents-empty", "set to sample")

      assert has_element?(
               view,
               ~s(#composition-call-intents-empty-step[href="/configure/intelligence?tab=labeling#setting-extract-call_policy"])
             )

      # The split still renders: everything honestly unlabeled.
      assert has_element?(view, "#composition-activity-split")
      assert has_element?(view, "#composition-activity-split-row-unlabeled")
      refute has_element?(view, "#composition-activity-split-row-fix")
    end
  end

  # The shipped call policy labels every eligible call (ADR-0077), so a page
  # explaining an absence with a sampling story described a setting nobody
  # had chosen. Each state gets its own reason.
  describe "a focused tool with no labeled calls" do
    setup %{content_snapshot: snapshot} do
      original = Application.get_env(:ixway, Extract)

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Extract, original),
          else: Application.delete_env(:ixway, Extract)
      end)

      TreeSnapshot.restore(snapshot)
      :ok
    end

    test "under the default policy, says every call is labeled and offers the backfill", %{
      conn: conn
    } do
      Application.put_env(:ixway, Extract, backend: ExtractStubBackend)

      view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      assert has_element?(view, "#composition-call-intents-empty", "Every eligible call")
      refute has_element?(view, "#composition-call-intents-empty", "sample")

      assert has_element?(
               view,
               ~s(#composition-call-intents-empty-step[href="/configure/instance?tab=operations#operation-card-extract"])
             )
    end

    test "with no backend, says labeling is off and links the setting", %{conn: conn} do
      Application.delete_env(:ixway, Extract)

      view = open(conn, ~p"/agents/composition?#{[tool: "Bash", window: :all]}")

      assert has_element?(view, "#composition-call-intents-empty", "Labeling is off")

      assert has_element?(
               view,
               ~s(#composition-call-intents-empty-step[href="/configure/intelligence?tab=labeling#setting-extract-backend"])
             )
    end
  end

  test "skills keep one pointer to the Skills tab and no activation-cost panel", %{
    metadata_snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)

    block =
      Repo.one!(
        from c in Ixway.Observe.ContentBlock,
          join: a in Ixway.Observe.TokenAttribution,
          on: a.block_hash == c.hash,
          where: a.tokens > 0,
          limit: 1,
          select: c.hash
      )

    Repo.update_all(from(c in Ixway.Observe.ContentBlock, where: c.hash == ^block),
      set: [invoked_kind: "skill_body", invoked_name: "review-check"]
    )

    Repo.update_all(
      from(t in Ixway.Observe.ToolCall, where: t.tool_name == "Bash"),
      set: [
        attributed_kind: "skill",
        attributed_name: "line-stats",
        attributed_source: "turn",
        attributed_confidence: "medium"
      ]
    )

    view = open(conn, ~p"/agents/composition?window=all")
    assert has_element?(view, "#composition-activations")
    assert has_element?(view, "#composition-skills-rows", "line-stats")

    # Activation spend per skill is the Skills tab's, not repeated here.
    refute has_element?(view, "#composition-activation-costs")
    refute has_element?(view, "#composition-invocation-cost")

    refute has_element?(view, "#composition-flame")
  end
end
