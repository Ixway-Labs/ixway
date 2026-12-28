defmodule IxwayWeb.MePagesTest do
  @moduledoc """
  The Personal pages (ADR-0212): each reads only the viewer's own custody,
  seeded beside another member's and the deployment's own key, and an owner
  reads only their own on /me.
  """
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Efficiency, Repo}
  alias Ixway.Execution.{App, Trace}
  alias Ixway.Gateway.Key
  alias Ixway.MyUsageFixtures, as: Fixtures
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    settings = [
      {"query.enabled", true},
      {"query.prose_visible", true},
      {"insights.individual_level", true},
      {"insights.min_group_size", 1},
      {"insights.individual_narratives", true}
    ]

    table = SettingsCache.table()
    cached = Map.new(settings, fn {k, _} -> {k, :ets.lookup(table, k)} end)

    on_exit(fn ->
      for {k, rows} <- cached do
        :ets.delete(table, k)
        Enum.each(rows, &:ets.insert(table, &1))
      end
    end)

    for {key, value} <- settings, do: Settings.put(key, value, nil, "me-pages-test")

    project = Fixtures.project()
    alice = Fixtures.person(project, model: "alice-model", cost: "0.50")
    bob = Fixtures.person(project, model: "bob-model", cost: "2.00")
    owner = Fixtures.person(project, role: "owner", model: "owner-model", cost: "1.00")
    shared = Fixtures.shared(project, model: "shared-model")
    %{project: project, alice: alice, bob: bob, owner: owner, shared: shared}
  end

  defp as(ctx, who), do: log_in_user(ctx.conn, Map.fetch!(ctx, who).user)

  defp open(ctx, who, path) do
    {:ok, view, _html} = live(as(ctx, who), path)
    # Efficiency bounds its SQL read at five seconds. Wait for that task to
    # finish before asserting custody and rendered results, including on a busy runner.
    _ = render_async(view, 6_000)
    view
  end

  defp row(view, table, id), do: has_element?(view, ".masu-row:has([id=\'#{table}-row-#{id}\'])")

  describe "Overview" do
    test "shows my figures and models, not another member's", ctx do
      view = open(ctx, :alice, ~p"/me")

      assert has_element?(view, "#me-requests", "4")
      assert row(view, "me-models", "alice-model")
      refute row(view, "me-models", "bob-model")
      refute row(view, "me-models", "shared-model")
      refute render(view) =~ "bob-model"
    end

    test "the model donut also reads in tokens, from my own requests only", ctx do
      Repo.update_all(from(r in RequestRecord, where: r.id in ^ctx.alice.ids),
        set: [usage: %{"input_tokens" => 1_000, "output_tokens" => 34}]
      )

      view = open(ctx, :alice, ~p"/me")

      assert has_element?(view, "#me-models-viz[data-measure=cost]")
      assert has_element?(view, "#me-models-viz-as-tokens #me-models-donut-tokens", "alice-model")
      refute has_element?(view, "#me-models-donut-tokens", "bob-model")
      # four requests of 1,034
      assert has_element?(view, "#me-models-donut-tokens", "4,136")
      assert has_element?(view, ".masu-row:has([id=\'me-models-row-alice-model\'])", "4,136")

      assert has_element?(
               view,
               "#me-models-donut-tokens a[href*='/me/requests'][href*='model=alice-model']"
             )
    end

    test "the token tile reads my Input → Output and cache-read share, never another's", ctx do
      # Unreported usage is unknown: the tile reads — on both sides, with no share.
      view = open(ctx, :alice, ~p"/me")
      assert has_element?(view, ".ix-stat:has(#me-tokens)", "—")
      refute has_element?(view, ".ix-stat:has(#me-tokens)", "% cache read")

      # Each of my four requests: raw 1,000 excluding 3,000 read from cache,
      # so Input is 4,000 and 16,000 in all, 12,000 of it (75.0%) a cache read.
      Repo.update_all(from(r in RequestRecord, where: r.id in ^ctx.alice.ids),
        set: [
          usage: %{"input_tokens" => 1_000, "cache_read_tokens" => 3_000, "output_tokens" => 250}
        ]
      )

      # Bob's and the shared key's tokens are not mine.
      Repo.update_all(
        from(r in RequestRecord, where: r.id in ^(ctx.bob.ids ++ ctx.shared.ids)),
        set: [usage: %{"input_tokens" => 900_000, "output_tokens" => 900_000}]
      )

      view = open(ctx, :alice, ~p"/me")
      tile = ".ix-stat:has(#me-tokens)"

      assert has_element?(view, "#{tile} [data-tip='16,000']")
      assert has_element?(view, "#{tile} [data-tip='1,000']")
      assert has_element?(view, tile, "75.0% cache read")
      refute has_element?(view, tile, "900")
      assert has_element?(view, "#me-tokens[href*='/me/requests']")
    end

    test "Spend leads while most requests are priced; the token tile leads below half", ctx do
      view = open(ctx, :alice, ~p"/me")
      assert has_element?(view, ".ix-stat-hero:has(#me-spend)")
      refute has_element?(view, ".ix-stat-hero:has(#me-tokens)")
      assert has_element?(view, ".ix-stat:has(#me-spend)", "Spend")
      refute has_element?(view, ".ix-stat:has(#me-spend)", "subtotal")

      # Three of my four requests unpriced: one priced, fewer than half.
      Repo.update_all(from(r in RequestRecord, where: r.id in ^tl(ctx.alice.ids)),
        set: [cost_usd: nil, unpriced: true]
      )

      view = open(ctx, :alice, ~p"/me")
      assert has_element?(view, ".ix-stat-hero:has(#me-tokens)")
      refute has_element?(view, ".ix-stat-hero:has(#me-spend)")
      assert has_element?(view, ".ix-stat:has(#me-spend)", "Spend, subtotal")
      assert has_element?(view, ".ix-stat:has(#me-spend)", "1 of 4 requests priced")
      assert has_element?(view, ".ix-stat:has(#me-spend)", "+3")
      assert has_element?(view, "#me-stats > :first-child #me-tokens")
    end

    test "a model whose requests recorded no usage draws no token arc", ctx do
      view = open(ctx, :alice, ~p"/me")

      assert has_element?(view, "#me-models-donut-tokens", "alice-model")
      refute has_element?(view, ~s(#me-models-donut-tokens [data-slice="alice-model"]))
    end

    test "an owner reads only their own custody", ctx do
      # Everyone else's usage stays off the owner's token tile.
      Repo.update_all(
        from(r in RequestRecord,
          where: r.id in ^(ctx.alice.ids ++ ctx.bob.ids ++ ctx.shared.ids)
        ),
        set: [usage: %{"input_tokens" => 5_000, "output_tokens" => 5_000}]
      )

      view = open(ctx, :owner, ~p"/me")
      assert has_element?(view, ".ix-stat:has(#me-tokens)", "—")
      refute has_element?(view, ".ix-stat:has(#me-tokens) [data-tip]")

      assert has_element?(view, "#me-requests", "4")
      assert row(view, "me-models", "owner-model")

      for other <- ~w(alice-model bob-model shared-model),
          do: refute(row(view, "me-models", other))

      assert row(view, "me-recent-sessions", ctx.owner.session_id)
      refute row(view, "me-recent-sessions", ctx.alice.session_id)
    end

    test "a person with no traffic gets the empty state", ctx do
      quiet = Fixtures.person(ctx.project)
      Repo.delete_all(from r in RequestRecord, where: r.id in ^quiet.ids)
      view = open(%{conn: ctx.conn, quiet: quiet}, :quiet, ~p"/me")

      assert has_element?(view, "#me-empty")
      refute has_element?(view, "#me-figures")
    end

    test "the shared picker patches the URL and the default is seven days", ctx do
      {:ok, view, _} = live(as(ctx, :alice), ~p"/me")
      assert has_element?(view, "#filter-window-week[checked]")
      refute has_element?(view, "#filter-window-hour")

      view |> form("#filters", %{"window" => "month"}) |> render_change()
      assert_patch(view, "/me?window=month")
      assert has_element?(view, "#filter-window-month[checked]")
    end

    test "a window outside the preset list still shows, checked", ctx do
      {:ok, view, _} = live(as(ctx, :alice), ~p"/me?window=quarter")
      assert has_element?(view, "#filter-window-quarter[checked]")
    end

    test "drills go to my session, my requests by model and my findings", ctx do
      view = open(ctx, :alice, ~p"/me")
      sid = ctx.alice.session_id

      assert has_element?(
               view,
               ".masu-row:has([id=\'me-recent-sessions-row-#{sid}\']) a[href^='/sessions/#{sid}']"
             )

      assert has_element?(
               view,
               ".masu-row:has([id=\'me-models-row-alice-model\']) a[href*='/me/requests']"
             )

      assert has_element?(view, "#me-spend[href*='/me/requests']")
      assert has_element?(view, "#me-outputs[href*='/me/outputs']")
      assert has_element?(view, "#me-open-findings[href='/me/findings']")
    end

    test "a session someone else also worked in leads to my own requests in it", ctx do
      sid = join(ctx.bob, ctx.alice)
      view = open(ctx, :alice, ~p"/me")
      row = ".masu-row:has([id='me-recent-sessions-row-#{sid}'])"

      refute has_element?(view, "#{row} a[href^='/sessions/']")
      assert has_element?(view, "#{row} a[href^='/me/requests'][href*='session=#{sid}']")
    end

    test "an owner still opens a session someone else also worked in", ctx do
      sid = join(ctx.bob, ctx.owner)
      view = open(ctx, :owner, ~p"/me")

      assert has_element?(
               view,
               ".masu-row:has([id='me-recent-sessions-row-#{sid}']) a[href^='/sessions/#{sid}']"
             )
    end
  end

  # `other`'s first request joins `person`'s session, so the session is no
  # longer wholly `person`'s and its page refuses a reader who is not org-wide.
  defp join(other, person) do
    Repo.update_all(from(r in RequestRecord, where: r.id == ^hd(other.ids)),
      set: [derived_session_id: person.session_id]
    )

    person.session_id
  end

  describe "Sessions" do
    test "lists my sessions and not another member's", ctx do
      view = open(ctx, :alice, ~p"/me/sessions")
      assert has_element?(view, "#session-#{ctx.alice.session_id}")
      refute has_element?(view, "#session-#{ctx.bob.session_id}")
      refute has_element?(view, "#session-#{ctx.shared.session_id}")
    end

    test "an owner lists only their own session", ctx do
      view = open(ctx, :owner, ~p"/me/sessions")
      assert has_element?(view, "#session-#{ctx.owner.session_id}")
      refute has_element?(view, "#session-#{ctx.alice.session_id}")
      refute has_element?(view, "#session-#{ctx.shared.session_id}")
    end

    test "rows drill to the session and the columns sort", ctx do
      view = open(ctx, :alice, ~p"/me/sessions")
      sid = ctx.alice.session_id

      assert has_element?(
               view,
               "#session-#{sid} a[href^='/sessions/#{sid}'][href*='via=my_sessions'][data-row-link]"
             )

      refute has_element?(view, "#session-#{sid}[phx-click]")
      assert has_element?(view, "#sort-sessions-requests")
      view |> element("#sort-sessions-requests") |> render_click()
      assert has_element?(view, "#sessions-table th[aria-sort='descending']")
    end

    test "empty state", ctx do
      quiet = Fixtures.person(ctx.project)
      Repo.delete_all(from r in RequestRecord, where: r.id in ^quiet.ids)
      view = open(%{conn: ctx.conn, quiet: quiet}, :quiet, ~p"/me/sessions")
      assert has_element?(view, "#sessions-empty")
    end
  end

  describe "Requests" do
    test "History lists my requests only", ctx do
      view = open(ctx, :alice, ~p"/me/requests")
      for id <- ctx.alice.ids, do: assert(has_element?(view, "#requests-#{id}"))

      for id <- ctx.bob.ids ++ ctx.shared.ids ++ ctx.owner.ids,
          do: refute(has_element?(view, "#requests-#{id}"))
    end

    test "an owner's History is their own", ctx do
      view = open(ctx, :owner, ~p"/me/requests")
      for id <- ctx.owner.ids, do: assert(has_element?(view, "#requests-#{id}"))

      for id <- ctx.alice.ids ++ ctx.shared.ids,
          do: refute(has_element?(view, "#requests-#{id}"))
    end

    test "a model filter narrows to it and clears", ctx do
      view = open(ctx, :alice, ~p"/me/requests?model=nothing")
      assert has_element?(view, "#requests-empty")
      assert has_element?(view, "#filter-chip-model-nothing")
      view |> element("#filter-chip-model-nothing-remove") |> render_click()
      assert_patch(view, "/me/requests")
    end

    test "rows drill to the request", ctx do
      view = open(ctx, :alice, ~p"/me/requests")
      id = hd(ctx.alice.ids)

      assert has_element?(
               view,
               "#requests-#{id} a[href^='/requests/#{id}'][href*='via=my_requests'][data-row-link]"
             )
    end

    test "Live keeps settled rows on my keys and drops everyone else's", ctx do
      {:ok, view, _} = live(as(ctx, :alice), ~p"/me/requests")
      view |> element("#requests-mode-live") |> render_click()
      assert_patch(view, "/me/requests?mode=live")
      assert has_element?(view, "#live-empty")

      mine = tail_row(ctx.alice.fixture.key.id, "live-mine")
      theirs = tail_row(ctx.bob.fixture.key.id, "live-theirs")

      send(view.pid, {:tail_digest, %{rows: [mine, theirs], started: [], closed: [], dropped: 3}})
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#requests-live-mine")
      refute has_element?(view, "#requests-live-theirs")
      assert has_element?(view, "#live-elided", "3")
    end
  end

  defp tail_row(key_id, id) do
    %{
      id: id,
      virtual_key_id: key_id,
      requested_at: DateTime.utc_now(),
      requested_model: "m",
      resolved_model: "m",
      backend_id: "local",
      status: "ok",
      http_status: 200,
      stream: false,
      ttft_ms: 10,
      duration_ms: 20,
      saving_usd: nil,
      session_id: nil,
      cost_usd: "0.0100",
      unpriced: false,
      input_tokens: 10,
      output_tokens: 2
    }
  end

  describe "Outputs" do
    test "lists my outputs by kind, not another member's", ctx do
      view = open(ctx, :alice, ~p"/me/outputs")
      [alice] = output_ids(ctx.alice)
      [bob] = output_ids(ctx.bob)

      assert row(view, "me-outputs", alice)
      refute row(view, "me-outputs", bob)
      assert has_element?(view, "#me-outputs-kinds-plot")
      assert has_element?(view, ".masu-row:has([id=\'me-outputs-row-#{alice}\'])", "Commit")
    end

    test "an owner shows only their own", ctx do
      view = open(ctx, :owner, ~p"/me/outputs")
      [owner] = output_ids(ctx.owner)
      [alice] = output_ids(ctx.alice)

      assert row(view, "me-outputs", owner)
      refute row(view, "me-outputs", alice)
    end

    test "a row opens the output, and its session stays in Personal", ctx do
      view = open(ctx, :alice, ~p"/me/outputs")
      [id] = output_ids(ctx.alice)
      sid = ctx.alice.session_id

      assert has_element?(
               view,
               ".masu-row:has([id=\'me-outputs-row-#{id}\']) a[data-row-link][href='/outputs/#{id}?via=my_outputs']"
             )

      assert has_element?(
               view,
               ".masu-row:has([id=\'me-outputs-row-#{id}\']) a[href='/sessions/#{sid}?via=my_outputs']"
             )
    end

    test "an output's session someone else also worked in leads to my requests in it", ctx do
      [id] = output_ids(ctx.alice)
      sid = join(ctx.bob, ctx.alice)
      view = open(ctx, :alice, ~p"/me/outputs")
      row = ".masu-row:has([id=\'me-outputs-row-#{id}\'])"

      assert has_element?(view, "#{row} a[data-row-link][href='/outputs/#{id}?via=my_outputs']")
      refute has_element?(view, "#{row} a[href*='/sessions/']")
      assert has_element?(view, "#{row} a[href^='/me/requests'][href*='session=#{sid}']")
    end

    test "an owner's output still opens a session someone else also worked in", ctx do
      [id] = output_ids(ctx.owner)
      sid = join(ctx.bob, ctx.owner)
      view = open(ctx, :owner, ~p"/me/outputs")

      assert has_element?(
               view,
               ".masu-row:has([id=\'me-outputs-row-#{id}\']) a[href='/sessions/#{sid}?via=my_outputs']"
             )
    end

    test "a kind narrows the list and says so", ctx do
      view = open(ctx, :alice, ~p"/me/outputs?kind=file")
      [id] = output_ids(ctx.alice)

      refute row(view, "me-outputs", id)
      assert has_element?(view, "#me-outputs-kind-chip", "File")
      assert has_element?(view, "#me-outputs-kinds-plot")
    end

    test "two output kinds retain both selections and include either kind", ctx do
      view = open(ctx, :alice, ~p"/me/outputs?kind=file")
      [id] = output_ids(ctx.alice)
      view |> form("#filters", %{"kind" => ["commit", "file"]}) |> render_change()
      render_async(view)

      assert row(view, "me-outputs", id)
      assert has_element?(view, "#filter-kind[multiple] option[value='commit'][selected]")
      assert has_element?(view, "#filter-kind option[value='file'][selected]")
    end

    test "locators and repositories follow the reader's own content", ctx do
      alice = open(ctx, :alice, ~p"/me/outputs")
      assert has_element?(alice, "#me-outputs-repositories-withheld")

      owner = open(ctx, :owner, ~p"/me/outputs")
      refute has_element?(owner, "#me-outputs-repositories-withheld")
      assert has_element?(owner, "#me-outputs-repositories-plot")
    end

    test "the empty state is one line", ctx do
      quiet = Fixtures.person(ctx.project)
      Repo.delete_all(from o in Ixway.Observe.Output, where: o.session_id == ^quiet.session_id)
      empty = open(%{conn: ctx.conn, quiet: quiet}, :quiet, ~p"/me/outputs")
      assert has_element?(empty, "#me-outputs-empty.ix-panel .ix-empty", "in this window")
    end
  end

  defp output_ids(person) do
    Repo.all(
      from o in Ixway.Observe.Output,
        where: o.session_id == ^person.session_id,
        select: type(o.id, Ecto.UUID)
    )
  end

  describe "Findings" do
    setup ctx do
      caller =
        Access.scope(
          Ixway.AccountsFixtures.user_fixture(%{
            role: "owner",
            people_read: true,
            content_read: true
          })
        )

      for who <- [ctx.alice, ctx.bob, ctx.owner] do
        f = who.fixture
        {:ok, _} = Efficiency.analyze(caller, f.project.id, since: f.since, until: f.until)
      end

      :ok
    end

    defp finding_ids(who) do
      {:ok, overview} = Efficiency.overview(who.scope, own_only: true)
      Enum.map(overview.examples, & &1.id)
    end

    test "the selected window narrows the report and only organization readers see the Efficiency link",
         ctx do
      view = open(ctx, :alice, ~p"/me/findings")
      assert has_element?(view, "#findings-stat-findings", "1")
      refute has_element?(view, "main p.italic a[href='/efficiency']")
      past = Date.utc_today() |> Date.add(-60) |> Date.to_iso8601()

      view
      |> form("#filters", %{"to" => past <> "T00:00"})
      |> render_change(%{"_target" => ["to"]})

      render_async(view)
      assert has_element?(view, "#me-findings-empty", "No findings in this window")
      refute has_element?(view, "#findings-stat-findings")
      owner = open(ctx, :owner, ~p"/me/findings")
      assert has_element?(owner, "main p.italic a[href='/efficiency']", "Go to Efficiency")
    end

    test "lists my findings with their type and tool, and hides another member's", ctx do
      view = open(ctx, :alice, ~p"/me/findings")
      [mine] = finding_ids(ctx.alice)
      [theirs] = finding_ids(ctx.bob)

      assert has_element?(view, "#findings-stat-findings", "1")
      assert has_element?(view, ".masu-row:has([id=\'findings-rows-row-#{mine}\'])", "read")

      assert has_element?(
               view,
               ".masu-row:has([id=\'findings-rows-row-#{mine}\'])",
               "Large tool result replay"
             )

      assert has_element?(view, ".masu-row:has([id=\'findings-rows-row-#{mine}\'])", "open")
      assert has_element?(view, "#findings-by-type", "Large tool result replay")
      assert has_element?(view, "#findings-by-day")
      assert has_element?(view, "#findings-replay #findings-stat-tokens")
      refute has_element?(view, "#findings-by-tool")
      refute has_element?(view, ".masu-row:has([id=\'findings-rows-row-#{theirs}\'])")
      refute render(view) =~ ctx.bob.session_id
    end

    test "By type bars and rows drill to this page narrowed to that type", ctx do
      view = open(ctx, :alice, ~p"/me/findings")
      href = "/me/findings?type=ixway.tool_result_replay"

      assert has_element?(view, "#findings-by-type-plot a[href='#{href}']")

      assert has_element?(
               view,
               "[id='findings-by-type-rows-row-ixway.tool_result_replay'] a[href='#{href}']"
             )

      narrowed = open(ctx, :alice, href)
      [mine] = finding_ids(ctx.alice)
      assert has_element?(narrowed, "[id='findings-rows-row-#{mine}']")

      other = open(ctx, :alice, ~p"/me/findings?type=ixway.retry_streak")
      refute has_element?(other, "[id='findings-rows-row-#{mine}']")
      assert has_element?(other, "#me-findings-empty")
    end

    test "an owner sees only their own finding, not the deployment's", ctx do
      view = open(ctx, :owner, ~p"/me/findings")
      [mine] = finding_ids(ctx.owner)
      all = for who <- [ctx.alice, ctx.bob], id <- finding_ids(who), do: id

      assert has_element?(view, ".masu-row:has([id=\'findings-rows-row-#{mine}\'])")

      for id <- all,
          do: refute(has_element?(view, ".masu-row:has([id=\'findings-rows-row-#{id}\'])"))
    end

    test "rows drill to the finding in Personal, and Overview counts my open ones", ctx do
      view = open(ctx, :alice, ~p"/me/findings")
      [mine] = finding_ids(ctx.alice)

      assert has_element?(
               view,
               ".masu-row:has([id=\'findings-rows-row-#{mine}\']) a[href='/efficiency/#{mine}?via=my_findings']"
             )

      assert has_element?(
               view,
               ".masu-row:has([id=\'findings-rows-row-#{mine}\']) a[href*='/sessions/#{ctx.alice.session_id}']"
             )

      overview = open(ctx, :alice, ~p"/me")
      assert has_element?(overview, "#me-open-findings", "1 open finding")
    end

    test "Overview counts and links the same period Findings lists", ctx do
      [mine] = finding_ids(ctx.alice)

      # Last seen before the default week, inside the thirty retained days.
      Ixway.Repo.update_all(
        from(f in Ixway.Efficiency.Finding, where: f.id == ^mine),
        set: [last_seen_at: DateTime.add(DateTime.utc_now(), -10, :day)]
      )

      week = open(ctx, :alice, ~p"/me")
      assert has_element?(week, "#me-open-findings[href='/me/findings']", "0 open findings")

      # A window past the retained days reads all of them on both pages.
      for window <- ~w(month quarter) do
        view = open(ctx, :alice, ~p"/me?window=#{window}")

        assert has_element?(
                 view,
                 "#me-open-findings[href='/me/findings?window=month']",
                 "1 open finding"
               )
      end
    end

    test "the notification bell counts my new findings and follows my access", ctx do
      [mine] = finding_ids(ctx.alice)
      view = open(ctx, :alice, ~p"/me")
      Tayori.Test.open_news(view)
      item = view |> element("#news-findings") |> render()
      assert item =~ "1 new finding in your work"
      assert item =~ ~s(href="/me/findings")

      # An owner who may read everyone's findings is told only about their own.
      owner = open(ctx, :owner, ~p"/me")
      Tayori.Test.open_news(owner)
      assert owner |> element("#news-findings") |> render() =~ "1 new finding in your work"

      Ixway.Repo.update_all(
        from(f in Ixway.Efficiency.Finding, where: f.id == ^mine),
        set: [review_state: "reviewed"]
      )

      Tayori.Test.close_news(view)
      Tayori.Test.open_news(view)
      refute has_element?(view, "#news-findings")
    end

    test "a finding in a session someone else also worked in leads to my requests in it", ctx do
      [mine] = finding_ids(ctx.alice)
      sid = join(ctx.bob, ctx.alice)
      view = open(ctx, :alice, ~p"/me/findings")
      row = ".masu-row:has([id='findings-rows-row-#{mine}'])"

      assert has_element?(view, row, String.slice(sid, 0, 8))
      refute has_element?(view, "#{row} a[href*='/sessions/']")
      assert has_element?(view, "#{row} a[href^='/me/requests'][href*='session=#{sid}']")
    end

    test "an owner's finding in a session someone else also worked in still opens it", ctx do
      [mine] = finding_ids(ctx.owner)
      sid = join(ctx.bob, ctx.owner)
      view = open(ctx, :owner, ~p"/me/findings")

      assert has_element?(
               view,
               ".masu-row:has([id='findings-rows-row-#{mine}']) a[href^='/sessions/#{sid}']"
             )
    end

    test "a finding opened from here lights Findings under Personal", ctx do
      [mine] = finding_ids(ctx.alice)
      view = open(ctx, :alice, "/efficiency/#{mine}?via=my_findings")

      lit =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#nav-sidebar a[aria-current]:not([aria-current=location])")
        |> Enum.map(&(&1 |> LazyHTML.attribute("href") |> List.first()))
        |> Enum.reject(&String.starts_with?(&1, "/configure"))

      assert lit == ["/me/findings"]
    end

    test "empty state", ctx do
      quiet = Fixtures.person(ctx.project)
      view = open(%{conn: ctx.conn, quiet: quiet}, :quiet, ~p"/me/findings")
      assert has_element?(view, "#me-findings-empty")
    end
  end

  describe "Applications" do
    test "renders only when I own one, and only my own", ctx do
      app = bind_app(ctx.alice, "alice-app")
      _other = bind_app(ctx.bob, "bob-app")
      view = open(ctx, :alice, ~p"/applications")
      refute has_element?(view, "#application-project-picker")
      refute has_element?(view, "#telemetry-credentials")
      assert has_element?(view, "#nav-home-org")

      assert redirected_to(get(log_in_user(ctx.conn, ctx.alice.user), "/me/applications")) ==
               "/applications?scope=mine"

      assert row(view, "me-apps", app.id)
      refute render(view) =~ "bob-app"

      assert has_element?(
               view,
               ".masu-row:has([id=\'me-apps-row-#{app.id}\']) a[href^='/applications/#{app.id}/runs']"
             )

      assert has_element?(view, "[id='me-runs'] a[href*='/applications/#{app.id}/runs/']")
    end

    test "an owner without an app sees one line, not the deployment's apps", ctx do
      _app = bind_app(ctx.alice, "alice-app")
      view = open(ctx, :owner, ~p"/applications?scope=mine")
      assert has_element?(view, "#me-applications-empty")
      refute render(view) =~ "alice-app"
    end
  end

  defp bind_app(person, name) do
    project_id = person.fixture.project.id
    now = DateTime.utc_now()

    app =
      Repo.insert!(%App{
        project_id: project_id,
        name: name,
        first_seen_at: now,
        last_seen_at: now
      })

    # An application is bound to a service key; its custodian is the person.
    Repo.insert!(%Key{
      name: "service key #{name}",
      project_id: project_id,
      key_hash: :crypto.strong_rand_bytes(32),
      custody_kind: "service",
      service_custodian_user_id: person.user.id,
      application_id: app.id
    })

    Repo.insert!(%Trace{
      project_id: project_id,
      application_id: app.id,
      trace_id: :crypto.strong_rand_bytes(16),
      name: "#{name}-run",
      started_at: now,
      ended_at: now,
      status_code: 1
    })

    app
  end
end
