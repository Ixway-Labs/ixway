defmodule IxwayWeb.SessionShowInsightsTest do
  @moduledoc "Turn insights, session summaries and output evidence."

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import IxwayWeb.SessionShowFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Extract, Identity, RequestRecord, Session, Tree}

  alias Ixway.Observe.Extract.{
    CallSelection,
    Eligibility,
    Insights,
    LabeledTurn,
    TurnInsight,
    Worker
  }

  alias Ixway.Observe.Output
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.OutputsCorpus
  alias Ixway.Repo
  alias IxwayWeb.Drill

  setup_all do
    %{
      content_snapshot: Ixway.TreeSnapshot.build(store_content: true)
    }
  end

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  describe "turn insights" do
    setup %{content_snapshot: snapshot} do
      original = Application.get_env(:ixway, Ixway.Observe.Extract)
      Application.put_env(:ixway, Ixway.Observe.Extract, backend: Ixway.ExtractStubBackend)

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Ixway.Observe.Extract, original),
          else: Application.delete_env(:ixway, Ixway.Observe.Extract)
      end)

      session_id = Ixway.TreeSnapshot.restore(snapshot)

      for turn_id <- Eligibility.eligible_turn_ids() do
        :ok =
          Worker.perform(%Oban.Job{
            args: Extract.automatic_args(%{"turn_id" => turn_id})
          })
      end

      for call <- CallSelection.selected_calls() do
        :ok =
          Worker.perform(%Oban.Job{
            args: Extract.automatic_args(%{"tool_call_id" => call.id})
          })
      end

      %{session_id: session_id}
    end

    test "the timeline's ledger reads the session as work done, not as a list of labels", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      # Coverage is stated, so every count below it can be sized.
      assert has_element?(view, "#path-coverage", "8 turns")
      assert has_element?(view, "#path-coverage", "8 labeled")

      # What the session produced, and the band over its turns.
      assert has_element?(view, "#path-products")
      assert has_element?(view, "#path-product-answer", "4")
      assert has_element?(view, "#turn-band")

      # The summary is prose at full width, in phases rather than table rows.
      assert has_element?(view, "#phase-0")
      assert has_element?(view, "#phase-0", "fixed the flaky login test")
      assert has_element?(view, "#phase-0", "fix")

      # Every one of the eight turns keeps its anchor (ADR-0033). An agent's consecutive turns
      # with one label are one row counting them, so the rows and their counts
      # add back up to the session's turns rather than to the labels behind
      # them.
      assert_every_turn_anchored(view, Insights.session_path(session_id))
      assert folded_turn_total(view) == 8
    end

    # The old panel disappeared when nothing was labeled, which conflated
    # "labeling is off", "the worker has not run", and "no turn is eligible"
    # into one blank space. An unlabeled turn is a row with a reason.
    test "an unlabeled turn is a row with a stated reason, never an omission", %{conn: conn} do
      Repo.delete_all(LabeledTurn)
      session_id = Repo.one!(from s in Session, select: type(s.id, Ecto.UUID))

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#path-coverage", "0 labeled")
      assert has_element?(view, "#path-coverage", "8 not labeled yet")

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(li[id^="turn-insight-"]))

      assert Enum.count(rows) == 8
      assert has_element?(view, ~s(li[id^="turn-insight-"]), "not labeled yet")
    end

    # Four absences, four literals (ADR-0034). An empty panel would collapse
    # them into one blank space that says nothing about which to act on.
    test "an unsummarized session names why, rather than showing nothing", %{
      conn: conn,
      session_id: session_id
    } do
      # On by default (ADR-0279), so the absence this asserts is an operator
      # who turned it off.
      assert {:ok, _} = Settings.put("extract.session_tier", false)
      on_exit(fn -> SettingsCache.delete("extract.session_tier") end)

      # The absence rides above the tabs like the summary it stands in for, so
      # it is the same statement on the flame graph as on the path.
      for view <- ~w(tree timeline) do
        {:ok, live_view, _html} = live(conn, ~p"/sessions/#{session_id}?view=#{view}")

        refute has_element?(live_view, "#session-summary")
        assert has_element?(live_view, "#session-summary-absent")
        # The corpus session is settled and its turns are labeled, but the tier
        # is off — that is the reason it must give, with the
        # setting that changes it rather than an environment variable.
        assert has_element?(live_view, "#session-summary-absent", "separate permission")

        assert has_element?(
                 live_view,
                 ~s(#session-summary-absent-step[href="/configure/intelligence?tab=labeling#setting-extract-session_tier"])
               )

        refute has_element?(live_view, "#session-summary-absent", "IXWAY_")
      end
    end

    # What a session was *for* is not a question about the flame graph, the
    # timeline or the bill — it qualifies all three. So the panel sits above
    # the tab bar and renders once, on whichever tab the reader is on.
    test "the session summary rides above the tabs, on every view", %{
      conn: conn,
      session_id: session_id
    } do
      summarize!(session_id)

      for view <- ~w(tree timeline replay billed) do
        {:ok, live_view, _html} = live(conn, ~p"/sessions/#{session_id}?view=#{view}")

        assert has_element?(live_view, "#session-summary", "flaky login test")

        panels =
          live_view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#session-summary")

        assert Enum.count(panels) == 1
      end
    end

    test "the header keeps three badges at most; the facts are behind one Properties disclosure",
         %{conn: conn, session_id: session_id} do
      summarize!(session_id)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      header =
        view |> element("#session-header") |> render() |> LazyHTML.from_fragment()

      assert length(Enum.to_list(LazyHTML.query(header, ".badge"))) <= 3

      assert has_element?(
               view,
               "#session-summary details#session-properties summary",
               "Properties · "
             )

      # Every facet the summary used to scatter above the tabs is inside it.
      for fact <-
            ~w(#session-outcome #session-facet-activity #session-facet-domain #session-facet-archetype) do
        assert has_element?(view, "#session-properties #{fact}")
      end

      refute has_element?(view, "#session-summary > .badge")
    end

    test "the summary keeps the reader’s choice across tabs, history patches and live updates", %{
      conn: conn,
      session_id: session_id
    } do
      summarize!(session_id)
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      for tab <- ~w(replay tree billed) do
        view |> element("#tab-#{tab}") |> render_click()
        assert has_element?(view, ~s(#toggle-summary[aria-expanded="true"]))
      end

      view |> element("#toggle-summary") |> render_click()

      for tab <- ~w(replay timeline tree) do
        render_patch(view, ~p"/sessions/#{session_id}?view=#{tab}")
        assert has_element?(view, ~s(#toggle-summary[aria-expanded="false"]))
        refute has_element?(view, "#session-properties")
      end

      drain_refresh(view)
      assert has_element?(view, ~s(#toggle-summary[aria-expanded="false"]))
      view |> element("#toggle-summary") |> render_click()
      assert has_element?(view, "#session-properties")
    end

    test "the session summary shows work context with evidence provenance", %{
      conn: conn,
      session_id: session_id
    } do
      summarize!(session_id)

      context = %{
        "contexts" => [
          %{
            "name" => "ixway",
            "repository" => "github.com/team/ixway",
            "workspace" => "~/projects/ixway",
            "source" => "observed"
          }
        ]
      }

      Repo.update_all(Ixway.Observe.Extract.SessionInsight, set: [work_context: context])
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      assert has_element?(view, "#session-work-context", "ixway")

      # One list: the name and its source, the detail behind a disclosure.
      assert has_element?(view, "#session-work-context-0", "observed")
      assert has_element?(view, "#session-work-context-0 details", "github.com/team/ixway")
      assert has_element?(view, "#session-work-context-0 details", "~/projects/ixway")

      # And in the header, opening the other sessions in its repository.
      assert has_element?(
               view,
               ~s(#session-header #session-project a[href^="/sessions?"][href*="work_repository=github.com"]),
               "ixway"
             )
    end

    test "one project prints once whatever its sources, and topics sit beside it", %{
      conn: conn,
      session_id: session_id
    } do
      summarize!(session_id)

      observed = %{"name" => "ixway", "source" => "observed", "workspace" => "~/projects/ixway"}
      inferred = %{"name" => "Ixway", "source" => "inferred"}
      site = %{"name" => "site", "source" => "observed", "workspace" => "~/projects/site"}

      Repo.update_all(Ixway.Observe.Extract.SessionInsight,
        set: [
          work_context: %{"contexts" => [observed, inferred, observed, site]},
          topics: ["OpenRouter", "coach.py"]
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      # The evidence names the project; the same name guessed is not another.
      assert has_element?(view, "#session-work-context-0", "observed")
      assert has_element?(view, "#session-work-context-0 details", "~/projects/ixway")
      assert has_element?(view, "#session-work-context-1", "site")
      refute has_element?(view, "#session-work-context-2")

      # No single repository to open: the header names the first and counts the rest.
      refute has_element?(view, "#session-header #session-project a")
      assert has_element?(view, "#session-header #session-project", "ixway")
      assert has_element?(view, "#session-header #session-project", "+1")

      # What the work was about is context, not a project.
      assert has_element?(view, "#session-topics #session-topic-0", "OpenRouter")
      assert has_element?(view, "#session-topics #session-topic-1", "coach.py")
      refute has_element?(view, "#session-header #session-project", "OpenRouter")
    end

    test "an unlabeled session names no project in its header", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      refute has_element?(view, "#session-project")
    end

    test "turn context names the project on every tab before a session summary exists", %{
      conn: conn,
      session_id: session_id
    } do
      context = %{
        "contexts" => [
          %{"name" => "ixway", "workspace" => "~/projects/ixway", "source" => "observed"}
        ]
      }

      Repo.update_all(TurnInsight, set: [work_context: context])

      for tab <- ~w(tree timeline replay billed) do
        {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=#{tab}")

        assert has_element?(view, "#session-summary-absent")
        assert has_element?(view, "#session-header #session-project", "ixway")

        assert has_element?(
                 view,
                 ~s(#session-project[title*="~/projects/ixway"][title*="observed"])
               )

        refute has_element?(view, "#session-project a")
        refute has_element?(view, "#session-project", "+")
      end
    end

    test "a summary retains available context without hiding a later turn's repository", %{
      conn: conn,
      session_id: session_id
    } do
      summarize!(session_id)

      old = %{
        "name" => "earlier",
        "repository" => "github.com/team/earlier",
        "source" => "observed"
      }

      latest = %{
        "name" => "ixway",
        "repository" => "github.com/team/ixway",
        "source" => "reported"
      }

      Repo.update_all(Ixway.Observe.Extract.SessionInsight,
        set: [work_context: %{"contexts" => [old]}]
      )

      Repo.update_all(TurnInsight, set: [work_context: %{"contexts" => [old, latest]}])
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#session-project", "+1")

      assert has_element?(
               view,
               ~s(#session-project[title*="github.com/team/ixway"][title*="reported"])
             )

      refute has_element?(view, "#session-project a")
      # The summary still shows what its own label knew, not a fabricated refresh.
      refute has_element?(view, "#session-work-context", "ixway")
    end

    test "a derivation refresh exposes new turn context without a session summary", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      refute has_element?(view, "#session-project")

      Repo.update_all(TurnInsight,
        set: [
          work_context: %{
            "contexts" => [
              %{
                "name" => "ixway",
                "repository" => "github.com/team/ixway",
                "source" => "observed"
              }
            ]
          }
        ]
      )

      send(view.pid, {:derived, %{session_id: session_id}})
      drain_refresh(view)

      assert has_element?(
               view,
               ~s(#session-project a[href*="work_repository=github.com"]),
               "ixway"
             )

      assert has_element?(view, "#session-summary-absent")

      # Retained memo rows alone cannot name a project after their anchors go.
      Repo.delete_all(LabeledTurn)
      send(view.pid, {:derived, %{session_id: session_id}})
      drain_refresh(view)
      refute has_element?(view, "#session-project")
    end

    test "metadata-only custody does not load or disclose labeled work context", %{conn: conn} do
      person = Ixway.MyUsageFixtures.person(Ixway.MyUsageFixtures.project())

      for turn_id <- Eligibility.eligible_turn_ids() do
        :ok = Worker.perform(%Oban.Job{args: Extract.automatic_args(%{"turn_id" => turn_id})})
      end

      Repo.update_all(TurnInsight,
        set: [
          work_context: %{"contexts" => [%{"name" => "private-project", "source" => "observed"}]}
        ]
      )

      assert Insights.for_session(person.session_id).turns != []
      own_conn = log_in_user(conn, person.user)
      {:ok, view, html} = live(own_conn, ~p"/sessions/#{person.session_id}")

      assert has_element?(view, "#session-metadata")
      refute html =~ "private-project"
      refute has_element?(view, "#session-project")
      refute Map.has_key?(assigns(view), :insights)
      refute Map.has_key?(assigns(view), :project_contexts)
    end

    test "a summarized session leads with its purpose and its evidence", %{
      conn: conn,
      session_id: session_id
    } do
      summarize!(session_id)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      refute has_element?(view, "#session-summary-absent")
      assert has_element?(view, "#session-summary", "flaky login test")
      assert has_element?(view, "#session-summary", "Focused task")

      # The stub claims `delivered`; the corpus has four detector-proven
      # products, so the claim stands and its evidence renders beside it.
      assert has_element?(view, "#session-outcome", "Delivered")
      assert has_element?(view, "#session-summary", "4 detector-proven products")
    end

    # ADR-0064: each facet names the other sessions like this one, and a
    # keyword the turns tagged with it — over all time, since a session is
    # not a window.
    test "the summary's facets open sessions like this one, its keywords the turns", %{
      conn: conn,
      session_id: session_id
    } do
      summarize!(session_id)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(
               view,
               ~s(#session-facet-archetype[href="/sessions?archetype=focused_task&via=sessions&window=all"])
             )

      assert has_element?(
               view,
               ~s(#session-outcome[href="/sessions?outcome=delivered&via=sessions&window=all"])
             )

      assert has_element?(
               view,
               ~s(#session-facet-activity[href="/sessions?activity=fix&via=sessions&window=all"])
             )

      assert has_element?(
               view,
               ~s(#session-keyword-login[href="/turns?keyword=login&via=sessions&window=all"])
             )

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#session-facet-archetype") |> render_click()

      {:ok, sessions, _html} = live(conn, to)
      assert has_element?(sessions, "#filter-chip-archetype-focused_task")
      assert has_element?(sessions, "#sessions-table tr#session-#{session_id}")

      {:ok, none, _html} = live(conn, ~p"/sessions?archetype=exploration&window=all")
      refute has_element?(none, "#sessions-table tr#session-#{session_id}")

      # The first drill navigated the view away; mount it again for the next.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#session-keyword-login") |> render_click()

      {:ok, turns, _html} = live(conn, to)
      assert has_element?(turns, "#filter-chip-keyword-login")
      assert has_element?(turns, "#turns-table .masu-body .masu-row")
    end

    # `/turns` admits an org-wide reader only, so a reader who opens this page
    # by custody sees the keyword without a link that would refuse them.
    test "a custody reader sees the keywords without a Turns link", %{
      conn: conn,
      session_id: session_id
    } do
      summarize!(session_id)

      project_id =
        Repo.one!(
          from r in RequestRecord,
            where: r.derived_session_id == type(^session_id, Ecto.UUID),
            limit: 1,
            select: r.project_id
        )

      member =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "member",
          people_read: false,
          content_read: false,
          self_content: true
        })

      Repo.insert!(%Ixway.Accounts.AccessGrant{
        user_id: member.id,
        project_id: project_id,
        role: "member"
      })

      key =
        Repo.insert!(%Ixway.Gateway.Key{
          name: "member key",
          project_id: project_id,
          key_hash: :crypto.strong_rand_bytes(32),
          custody_kind: "personal",
          owner_user_id: member.id
        })

      Repo.update_all(
        from(r in RequestRecord, where: r.derived_session_id == type(^session_id, Ecto.UUID)),
        set: [virtual_key_id: key.id]
      )

      {:ok, view, _html} =
        live(log_in_user(conn, member), ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "span#session-keyword-login", "login")
      refute has_element?(view, ~s(a[href^="/turns"]))
    end

    # ADR-0041. ADR-0040 split the settle window from identity's, so every
    # resume between thirty minutes and twenty-four hours now bridges into a
    # session that already carries a label describing less than it contains.
    # The panel used to render that as a confident purpose with no signal.
    test "a summary the conversation has outrun says so", %{conn: conn, session_id: session_id} do
      summarize!(session_id)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      refute has_element?(view, "#session-summary-stale")

      # The conversation continues after the label was anchored.
      Repo.update_all(
        from(s in Session, where: s.id == type(^session_id, Ecto.UUID)),
        set: [last_seen_at: DateTime.utc_now()]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      # Behind, not wrong — so the summary still renders, with the caveat.
      assert has_element?(view, "#session-summary-stale")
      assert has_element?(view, "#session-summary", "flaky login test")
    end

    # `?view=path` is load-bearing — `/insights` links every work-product row
    # to it — so it stays accepted, renders the merged tab, and patches to
    # the canonical URL so a bookmark heals itself and the right tab lights.
    test "the path alias renders the timeline and patches to it", %{
      conn: conn,
      session_id: session_id
    } do
      # Opened directly: the merged tab, under the alias, with the right tab lit.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=path")

      assert has_element?(view, "#waterfall")
      assert has_element?(view, "#path-coverage")
      assert has_element?(view, "#tab-timeline[aria-selected='true']")
      refute has_element?(view, "#tab-path")
      assert assigns(view).view == "timeline"

      # Reached by a patch — a link from `/insights` — it rewrites itself to
      # the canonical URL, carrying the filters across with it.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      render_patch(view, ~p"/sessions/#{session_id}?view=path")
      assert_patched(view, ~p"/sessions/#{session_id}?via=sessions&view=timeline")
      assert has_element?(view, "#path-coverage")

      render_patch(view, ~p"/sessions/#{session_id}?view=path&status=ok")
      assert_patched(view, ~p"/sessions/#{session_id}?status=ok&via=sessions&view=timeline")
    end

    test "labeled calls carry their intent in the tool-call table", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      # Call selection labels the session's three threshold-crossing calls; the
      # others say nothing rather than something invented.
      assert has_element?(view, "#tool-calls [role=gridcell]", "listed the failing tests")

      selected = CallSelection.selected_calls() |> Enum.map(& &1.id)

      for id <- selected do
        assert has_element?(view, grid_row("tool-calls", id), "listed the failing tests")
      end
    end

    test "the tree tab does not pay for the path read; the timeline does", %{
      conn: conn,
      session_id: session_id
    } do
      # `session_path/1` is several joins and belongs off the tab every
      # session opens on — and off the 400ms live refresh `shared/1` runs.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      refute has_element?(view, "#path-coverage")
      refute has_element?(view, "#turn-band")
      assert is_nil(assigns(view)[:path])

      view |> element("#tab-timeline") |> render_click()
      assert has_element?(view, "#path-coverage")
    end

    test "flame frames carry the insight line for labeled turns and calls", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, _total} = Tree.build(session_id)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      html = render(view)

      # Turn frames match on the ref they already carry.
      assert html =~ ~s(data-tip-insight="fixed the flaky login test")

      frames =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(.flame-frame[data-tip-insight]))

      assert Enum.count(frames) >= 5

      # The call tier's intent rides the labeled calls' tool-block frames,
      # which sit below the root zoom's depth cap — zoom to the subagent the
      # way a reader would, and the re-annotated frames carry it.
      subagent_key =
        Repo.one!(
          from f in Ixway.Observe.FlameNode,
            where: f.kind == "agent" and f.name == "subagent",
            select: f.sort_key
        )

      zoomed = render_click(view, "zoom", %{"key" => subagent_key})
      assert zoomed =~ ~s(data-tip-insight="listed the failing tests")
    end

    test "timeline bars say which turn each request was serving", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert render(view) =~ ~s(data-tip-insight="fixed the flaky login test")
    end
  end

  # A session summary is only written for a settled session with the tier on,
  # so a test that wants one has to arrange both and then run the pass.
  defp summarize!(session_id) do
    Application.put_env(:ixway, Ixway.Observe.Extract,
      backend: Ixway.ExtractStubBackend,
      session_tier: true
    )

    past = DateTime.add(DateTime.utc_now(), -(Identity.idle_boundary_seconds() + 60))

    Repo.update_all(
      from(s in Session, where: s.id == type(^session_id, Ecto.UUID)),
      set: [last_seen_at: past]
    )

    :ok =
      Worker.perform(%Oban.Job{
        args: Extract.automatic_args(%{"session_id" => session_id})
      })
  end

  # Rows plus what each fold stands for beyond itself.
  defp folded_turn_total(view) do
    document = view |> render() |> LazyHTML.from_fragment()
    rows = document |> LazyHTML.query(~s(#session-path li[id^="turn-insight-"])) |> Enum.count()

    extra =
      document
      |> LazyHTML.query(~s(#session-path [id^="turn-repeats-"]))
      |> Enum.map(fn badge ->
        badge
        |> LazyHTML.text()
        |> String.trim()
        |> String.trim_leading("×")
        |> String.to_integer()
      end)
      |> Enum.map(&(&1 - 1))
      |> Enum.sum()

    rows + extra
  end

  describe "outputs (ADR-0067)" do
    setup do
      session_id = OutputsCorpus.seed_and_derive()
      {:ok, _total} = Tree.build(session_id)
      # The project opts in to links out.
      {:ok, _setting} = Settings.put("outputs.external_links", true)
      on_exit(fn -> :ets.delete(SettingsCache.table(), "outputs.external_links") end)
      %{session_id: session_id}
    end

    test "the timeline's strip counts the session's outputs by kind and links each",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#session-outputs")
      refute has_element?(view, "#session-outputs-empty")
      assert has_element?(view, "#session-outputs-commit", "2 commits")
      assert has_element?(view, "#session-outputs-pull_request", "1 PR")
      assert has_element?(view, "#session-outputs-file", "1 file")

      commit = Repo.one!(from o in Output, where: o.locator == "0123abc")
      file = Repo.one!(from o in Output, where: o.kind == "file")
      pr = Repo.one!(from o in Output, where: o.kind == "pull_request")

      # Every chip opens the output's own page (ADR-0067 slice 2).
      for output <- [commit, file, pr] do
        assert has_element?(
                 view,
                 ~s|#session-output-#{output.id}[href="#{Drill.to({:output, output.id}, %{via: :sessions})}"]|
               )
      end

      # A resolved repository links out beside the chip, in a new tab, with
      # `rel="noopener"` — the project opted in above.
      assert has_element?(
               view,
               ~s|#session-output-#{commit.id}-external[href="https://github.com/example/repo/commit/0123abc"][rel="noopener"]|
             )

      assert has_element?(
               view,
               ~s|#session-output-#{pr.id}-external[href="https://github.com/example/repo/pull/1"][rel="noopener"]|
             )

      # A path never links out.
      refute has_element?(view, "#session-output-#{file.id}-external")
    end

    test "each turn row carries chips for the outputs its calls produced",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      commit = Repo.one!(from o in Output, where: o.locator == "0123abd")

      assert has_element?(view, "#turn-outputs-#{commit.turn_id}")
      # The -q commit was produced in one call and pushed in another: two
      # chips on the one turn, one per role, each opening the output.
      assert has_element?(view, "#turn-output-#{commit.turn_id}-#{commit.id}-produced", "0123abd")
      assert has_element?(view, "#turn-output-#{commit.turn_id}-#{commit.id}-pushed", "pushed")

      assert has_element?(
               view,
               ~s|#turn-output-#{commit.turn_id}-#{commit.id}-pushed[href="#{Drill.to({:output, commit.id}, %{via: :sessions})}"]|
             )
    end

    test "a call's detail says what that call produced", %{conn: conn, session_id: session_id} do
      commit = Repo.one!(from o in Output, where: o.locator == "0123abd")

      # The attribution filed under one role names the call that produced it
      # — the same rows the turn row groups, read from the call's side.
      call_id =
        Repo.one!(
          from at in Ixway.Observe.OutputAttribution,
            where: at.output_id == type(^commit.id, :binary_id) and at.role == "produced",
            select: type(at.tool_call_id, Ecto.UUID)
        )

      assert call_id,
             "the corpus files no call-level attribution — the assertion below is vacuous"

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline&call=#{call_id}")

      assert has_element?(
               view,
               ~s|#call-detail-#{call_id}-outputs a[href="#{Drill.to({:output, commit.id}, %{via: :sessions})}"]|
             )
    end
  end

  describe "on a fresh install, with no labeling backend" do
    setup do
      original = Application.get_env(:ixway, Ixway.Observe.Extract)
      Application.delete_env(:ixway, Ixway.Observe.Extract)

      on_exit(fn ->
        if original, do: Application.put_env(:ixway, Ixway.Observe.Extract, original)
      end)

      :ok
    end

    # The adopter's first session: nothing labeled, and the page must say
    # why in the product's own terms — the setting, one click away — rather
    # than a shell command or an environment variable.
    test "every tab says labeling is off and links the setting, with no command", %{conn: conn} do
      assert IxwayWeb.Labeling.state() == :off
      session_id = seeded_session()

      for tab <- ~w(tree timeline replay billed) do
        {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=#{tab}")

        assert has_element?(view, "#session-summary-absent", "Labeling is off")

        assert has_element?(
                 view,
                 ~s(a#session-summary-absent-step[href="/configure/intelligence?tab=labeling#setting-extract-backend"])
               )

        text = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

        refute text =~ "`", "a literal backtick on the #{tab} tab"
        refute text =~ "mix ixway", "a mix task on the #{tab} tab"
        refute text =~ "IXWAY_", "an env var on the #{tab} tab"
        refute text =~ ~r/ADR-\d|§/, "a citation on the #{tab} tab"
      end
    end

    test "an unlabeled turn says labeling is off, and the ledger links the setting", %{
      conn: conn,
      content_snapshot: snapshot
    } do
      session_id = Ixway.TreeSnapshot.restore(snapshot)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, ~s(li[id^="turn-insight-"]), "labeling is off")
      assert has_element?(view, "#path-coverage", "not labeled — labeling is off")
      assert has_element?(view, "#path-labeling", "Labeling is off")

      assert has_element?(
               view,
               ~s(a#path-labeling-step[href="/configure/intelligence?tab=labeling#setting-extract-backend"])
             )
    end
  end

  describe "the flame graph before anything is analysed" do
    # The tree is computed on read, so the Rebuild control the
    # empty state used to point at is gone; the copy has to say when the
    # tree appears and what to do if it never does.
    test "says when the tree appears and offers a re-run, not a missing button", %{conn: conn} do
      session_id = seeded_session()
      Repo.delete_all(Ixway.Observe.TokenAttribution)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#tree-empty", "appears seconds after each request is analysed")
      refute has_element?(view, "#tree-empty", "Rebuild")
      refute has_element?(view, "#tree-empty", "…")
      refute has_element?(view, "#tree-empty", "mix ")

      assert has_element?(
               view,
               ~s(a#tree-empty-reanalyse[href="/configure/instance?tab=operations#operation-card-reingest"])
             )

      assert has_element?(view, "#tree-empty code", session_id)

      assert has_element?(view, "#session-composition-empty", "analysed")
      refute has_element?(view, "#session-composition")
      assert has_element?(view, "#tool-calls-empty", "No tool calls recorded")
      refute has_element?(view, "#tool-calls")
    end
  end

  describe "outputs (ADR-0067) on a session that produced none" do
    test "the strip says so rather than showing nothing", %{conn: conn} do
      session_id = seeded_session()
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#session-outputs-empty")
      refute has_element?(view, "#session-outputs-counts")
    end
  end
end
