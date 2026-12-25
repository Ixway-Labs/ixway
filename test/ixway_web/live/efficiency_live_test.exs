defmodule IxwayWeb.EfficiencyLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import IxwayWeb.EfficiencyLiveFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Efficiency, EfficiencyFixtures, MyUsageFixtures, Repo}
  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.Efficiency.{Finding, Method, Occurrence, Scan}
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.Settings
  alias IxwayWeb.AccessPolicy

  setup [:project_access, :restore_narratives]

  test "tool definition findings show supplied bytes and calls, never tokens or cost", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)

    corpus =
      EfficiencyFixtures.seed(
        caller: caller,
        tools: [EfficiencyFixtures.tool_definition("deploy")]
      )

    {:ok, %{finding_ids: [id]}} =
      Efficiency.analyze(caller, corpus.project.id,
        type_id: "ixway.tool_definition_exposure",
        since: corpus.since,
        until: corpus.until
      )

    {:ok, [issue]} =
      Efficiency.issues(caller,
        project_id: corpus.project.id,
        type_id: "ixway.tool_definition_exposure"
      )

    conn = log_in_user(ctx.conn, operator)
    {:ok, inbox, _} = open_live(conn, ~p"/efficiency?project_id=#{corpus.project.id}")
    assert has_element?(inbox, ".efficiency-issue-exposure", "Not attributed")
    assert has_element?(inbox, ".efficiency-issue-input-cost", "Provider loading unknown")

    {:ok, detail, _} = open_live(conn, ~p"/efficiency?issue=#{issue.id}")

    assert has_element?(
             detail,
             ".masu-row:has([id='efficiency-issue-examples-row-#{id}'])",
             "Tool definition supplied repeatedly"
           )

    {:ok, example, _} = open_live(conn, ~p"/efficiency/#{id}")
    assert has_element?(example, "#efficiency-explanation", "Requests")
    assert_no_page_diff(example)

    assert has_element?(
             example,
             "#efficiency-definition-exposure",
             "0 across 1 supplying sessions"
           )

    refute has_element?(example, "#efficiency-finding-exposure")
    refute has_element?(example, ".efficiency-accounting-limits")
    assert has_element?(example, "#efficiency-provenance", "definitions of at least 4,096")
  end

  test "retry findings show failed attempts and error results, never tokens or cost", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)
    attempt = %{tool: "Bash", input: %{"command" => "mix compile"}, error: true, result: "boom"}

    corpus =
      EfficiencyFixtures.seed_attempts(caller: caller, attempts: [attempt, attempt, attempt])

    {:ok, %{finding_ids: [id]}} =
      Efficiency.analyze(caller, corpus.project.id,
        type_id: "ixway.retry_streak",
        since: corpus.since,
        until: corpus.until
      )

    conn = log_in_user(ctx.conn, operator)
    {:ok, inbox, _} = open_live(conn, ~p"/efficiency?project_id=#{corpus.project.id}")
    assert has_element?(inbox, ".efficiency-issue-exposure", "Not attributed")

    {:ok, example, _} = open_live(conn, ~p"/efficiency/#{id}")
    assert has_element?(example, "h2", "Same tool call failed repeatedly")
    assert has_element?(example, "#efficiency-retry-attempts", "Bash")
    assert has_element?(example, "#efficiency-retry-attempts", "3 with one input")
    assert has_element?(example, "#efficiency-retry-attempts", "The same error every time")
    refute has_element?(example, "#efficiency-finding-exposure")
    refute has_element?(example, "#efficiency-definition-exposure")
    refute has_element?(example, ".efficiency-accounting-limits")
    assert has_element?(example, "#efficiency-provenance", "at least 3 failed calls")
  end

  test "each type's header sits directly above its own recommendations", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)

    corpus =
      EfficiencyFixtures.seed(
        caller: caller,
        tools: [EfficiencyFixtures.tool_definition("deploy")]
      )

    window = [since: corpus.since, until: corpus.until]

    for type_id <- ~w(ixway.tool_result_replay ixway.tool_definition_exposure) do
      {:ok, _} = Efficiency.analyze(caller, corpus.project.id, [type_id: type_id] ++ window)
    end

    {:ok, issues} = Efficiency.issues(caller, project_id: corpus.project.id)
    type_of = Map.new(issues, &{&1.id, &1.type_id})
    conn = log_in_user(ctx.conn, operator)
    {:ok, inbox, _} = open_live(conn, ~p"/efficiency?project_id=#{corpus.project.id}")

    sequence =
      inbox
      |> element("#efficiency-findings")
      |> render()
      |> then(&LazyHTML.from_fragment("<table>" <> &1 <> "</table>"))
      |> LazyHTML.query("tbody > tr")
      |> Enum.map(fn row ->
        [id] = LazyHTML.attribute(row, "id")

        case id do
          "efficiency-group-" <> _ -> {:header, LazyHTML.text(row)}
          _ -> {:row, Enum.find_value(type_of, fn {issue, type} -> id =~ issue && type end)}
        end
      end)

    assert [{:header, first} | _] = sequence
    assert length(sequence) == 4

    # Every row's type matches the nearest header above it.
    Enum.reduce(sequence, nil, fn
      {:header, text}, _ ->
        if text =~ "Tool definition",
          do: "ixway.tool_definition_exposure",
          else: "ixway.tool_result_replay"

      {:row, type}, current ->
        assert type == current
        current
    end)

    # The count lives in the Findings tile and the scope line, not in each header.
    refute first =~ "recommendation"
  end

  test "token-first impact separates attributed input estimates from whole-request costs", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed()
    price_and_count(corpus)

    {:ok, _} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    {:ok, [issue]} = Efficiency.issues(caller, project_id: corpus.project.id)
    {:ok, [finding]} = Efficiency.list(caller, project_id: corpus.project.id)
    conn = log_in_user(ctx.conn, operator)
    {:ok, inbox, _} = open_live(conn, ~p"/efficiency?project_id=#{corpus.project.id}")
    assert has_element?(inbox, ".efficiency-issue-exposure", "400")
    assert has_element?(inbox, ".efficiency-issue-exposure", "Stored-representation estimate")
    assert has_element?(inbox, ".efficiency-issue-input-cost", "estimated")
    assert has_element?(inbox, ".efficiency-issue-input-cost", "4 / 4 requests estimated")
    refute has_element?(inbox, ".efficiency-issue-input-cost", "—")
    refute has_element?(inbox, ".efficiency-issue-input-cost .ix-money-more")
    {:ok, example, _} = open_live(conn, ~p"/efficiency/#{finding.id}")
    assert has_element?(example, "#efficiency-finding-exposure", "400")

    assert has_element?(
             example,
             ".efficiency-accounting-limits",
             "result's cache location is unknown"
           )

    assert has_element?(example, ".efficiency-accounting-limits", "Catalog (4 requests)")
    assert has_element?(example, "#efficiency-metrics", "$1.20")

    Repo.update_all(from(r in RequestRecord, where: r.id == ^hd(corpus.ids)),
      set: [total_input_tokens: nil, cost_usd: nil]
    )

    {:ok, partial, _} = open_live(conn, ~p"/efficiency?issue=#{issue.id}")

    # A priced subtotal carries the requests it leaves out as a `+N` badge.
    assert has_element?(
             partial,
             "#efficiency-issue-exposure .efficiency-attributable-cost .ix-money-more",
             "+1"
           )

    assert has_element?(
             partial,
             "#efficiency-issue-exposure .efficiency-attributable-cost",
             "3 / 4 requests estimated"
           )

    assert has_element?(
             partial,
             "#efficiency-issue-exposure .efficiency-whole-request-cost",
             "$0.90"
           )

    assert has_element?(
             partial,
             "#efficiency-issue-exposure .efficiency-whole-request-cost .ix-money-more",
             "+1"
           )

    assert has_element?(
             partial,
             ".efficiency-accounting-limits",
             "Input usage or recorded input pricing is incomplete: 1 request"
           )

    assert has_element?(
             partial,
             ".efficiency-accounting-limits",
             "Usage coverage: 3 / 4 requests"
           )

    Repo.update_all(from(r in RequestRecord, where: r.id in ^corpus.ids),
      set: [total_input_tokens: nil, cost_usd: Decimal.new("0.30")]
    )

    {:ok, unknown, _} = open_live(conn, ~p"/efficiency?project_id=#{corpus.project.id}")
    assert has_element?(unknown, ".efficiency-issue-input-cost", "—")
    assert has_element?(unknown, ".efficiency-issue-input-cost", "0 / 4 requests estimated")

    assert has_element?(
             unknown,
             ".efficiency-whole-request-cost",
             "Spend on whole requests: $1.20"
           )

    refute has_element?(unknown, ".efficiency-whole-request-cost .ix-money-more")
  end

  test "the findings overview sits above the finding groups and follows the filter", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    caller = Access.scope(user_fixture())
    corpus = EfficiencyFixtures.seed(tool: "grep")

    {:ok, _} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    {:ok, %{examples: [example]}} =
      Efficiency.overview(caller, project_id: corpus.project.id)

    conn = log_in_user(ctx.conn, caller.user)

    {:ok, view, _} = open_live(conn, ~p"/efficiency?project_id=#{corpus.project.id}")
    assert has_element?(view, "#findings-stat-findings", "1")
    assert has_element?(view, "#findings-stat-findings.ix-stat-hero", "1")

    # One list: the finding groups below carry the drill and the review state.
    refute has_element?(view, "#findings-list")
    refute has_element?(view, "#findings-rows")
    assert has_element?(view, "#efficiency-findings-table th", "Review")
    assert has_element?(view, "#efficiency-findings a[href^='/efficiency?issue=']")
    refute has_element?(view, "#findings-stat-recommendations")
    assert example.id

    {:ok, dismissed, _} =
      open_live(conn, ~p"/efficiency?project_id=#{corpus.project.id}&status=dismissed")

    refute has_element?(dismissed, "#findings-overview")
    assert has_element?(dismissed, "#efficiency-empty")
  end

  test "findings page keeps the full summary and lists each finding group once", ctx do
    caller = Access.scope(user_fixture())
    corpus = EfficiencyFixtures.seed(caller: caller)

    {:ok, %{finding_ids: [id]}} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    finding = Repo.get!(Finding, id)
    occurrences = Repo.all(from o in Occurrence, where: o.finding_id == ^id)

    copies =
      for _ <- 1..25 do
        finding
        |> Map.take(Finding.__schema__(:fields))
        |> Map.merge(%{id: Ecto.UUID.generate(), group_key: Ecto.UUID.generate()})
      end

    Repo.insert_all(Finding, copies)

    Repo.insert_all(
      Occurrence,
      for copy <- copies, occurrence <- occurrences do
        occurrence
        |> Map.take(Occurrence.__schema__(:fields))
        |> Map.merge(%{id: Ecto.UUID.generate(), finding_id: copy.id})
      end
    )

    {:ok, view, _} =
      ctx.conn
      |> log_in_user(caller.user)
      |> open_live(~p"/efficiency?project_id=#{corpus.project.id}")

    assert has_element?(view, "#findings-stat-findings", "26")
    assert has_element?(view, "#findings-stat-requests", "4")
    refute has_element?(view, "#findings-stat-recommendations")
    refute has_element?(view, "#findings-rows")
    assert has_element?(view, "#efficiency-findings td:nth-child(3)", "26 findings")
  end

  test "the findings overview lists other types by type, without re-sent figures", ctx do
    caller = Access.scope(user_fixture())

    retry =
      EfficiencyFixtures.seed_attempts(
        caller: caller,
        attempts:
          for(
            _ <- 1..3,
            do: %{tool: "Bash", input: %{"command" => "mix compile"}, error: true, result: "no"}
          )
      )

    {:ok, %{finding_ids: [id]}} =
      Efficiency.analyze(caller, retry.project.id,
        type_id: "ixway.retry_streak",
        since: retry.since,
        until: retry.until
      )

    conn = log_in_user(ctx.conn, caller.user)
    {:ok, view, _} = open_live(conn, ~p"/efficiency?project_id=#{retry.project.id}")

    assert id
    assert has_element?(view, "#findings-by-type", "Repeated unsuccessful attempts")
    assert has_element?(view, "#findings-stat-sessions", "1")
    refute has_element?(view, "#findings-replay")
    # One name per type across the overview and the recommendations below it.
    assert has_element?(view, "#efficiency-findings-table tr", "Repeated unsuccessful attempts")
    refute render(view) =~ "1 recommendation"
  end

  test "partial local counts show a known subtotal and mixed vocabularies stay unknown", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    operator = user_fixture()
    caller = Access.scope(operator)
    first = EfficiencyFixtures.seed(since: DateTime.add(DateTime.utc_now(), -600))

    second =
      EfficiencyFixtures.seed(
        project: first.project,
        key: first.key,
        since: DateTime.add(DateTime.utc_now(), -300)
      )

    price_and_count(first)
    price_and_count(second)

    result_hash =
      second.ids
      |> hd()
      |> Sequence.input_blocks()
      |> Enum.find(&(&1.block_type == "tool_result"))
      |> Map.fetch!(:hash)

    Repo.update_all(from(b in "content_blocks", where: b.hash == ^result_hash),
      set: [token_len: nil]
    )

    {:ok, _} =
      Efficiency.analyze(caller, first.project.id, since: first.since, until: second.until)

    {:ok, [issue]} = Efficiency.issues(caller, project_id: first.project.id)
    conn = log_in_user(ctx.conn, operator)
    {:ok, partial, _} = open_live(conn, ~p"/efficiency?issue=#{issue.id}")
    assert has_element?(partial, "#efficiency-issue-exposure .efficiency-token-exposure", "400")

    assert has_element?(
             partial,
             "#efficiency-issue-exposure .efficiency-token-exposure",
             "known subtotal"
           )

    assert has_element?(
             partial,
             "#efficiency-issue-exposure .efficiency-token-exposure",
             "4 / 8 input positions counted"
           )

    Repo.update_all(from(b in "content_blocks", where: b.hash == ^result_hash),
      set: [token_len: 100, tokenizer: "other/tokenizer@abcdef012345"]
    )

    {:ok, mixed, _} = open_live(conn, ~p"/efficiency?issue=#{issue.id}")
    assert has_element?(mixed, "#efficiency-issue-exposure .efficiency-token-exposure", "—")

    assert has_element?(
             mixed,
             "#efficiency-issue-exposure .efficiency-token-exposure",
             "Mixed tokenizer vocabularies cannot be added"
           )

    refute has_element?(mixed, "#efficiency-issue-exposure .efficiency-token-exposure", "800")

    assert has_element?(
             mixed,
             "#efficiency-issue-exposure .efficiency-attributable-cost .ix-money-more"
           )
  end

  test "a project's configurer asks Ixway to scan it now; members have no such button", ctx do
    {:ok, member, _html} = open_live(ctx.conn, ~p"/efficiency?project_id=#{ctx.project.id}")
    refute has_element?(member, "#efficiency-scan")
    render_click(member, "scan", %{})
    assert has_element?(member, "#efficiency-error", "permission to configure it")
    refute Repo.exists?(Scan)

    operator = user_fixture()
    {:ok, view, _html} = open_live(log_in_user(ctx.conn, operator), ~p"/efficiency")
    assert has_element?(view, "#efficiency-scan[disabled]")

    view
    |> form("#efficiency-filter", filter: %{project_id: [ctx.project.id], status: []})
    |> render_change()

    render_async(view, 5_000)
    refute has_element?(view, "#efficiency-scan[disabled]")
    view |> element("#efficiency-scan") |> render_click()
    assert render(view) =~ "Scan queued"

    scans = Repo.all(Scan)
    assert length(scans) == length(Method.type_ids())
    assert Enum.all?(scans, &(&1.project_id == ctx.project.id and &1.mode == "manual"))
    assert Enum.all?(scans, &(&1.actor["authority_actor_id"] == operator.id))
  end

  test "authorized project scan history shows fixed windows and honest completion", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)
    {:ok, job} = Efficiency.enqueue(caller, ctx.project.id)
    scan = Repo.get!(Scan, job.args["scan_id"])
    completed = DateTime.utc_now()

    Repo.update!(
      Ecto.Changeset.change(scan,
        status: "complete",
        pages: 3,
        requests: 125,
        positions: 640,
        completed_at: completed,
        coverage: %{
          "requests_without_derived_identity" => 2,
          "requests_excluded_transformed" => 1,
          "requests_with_unknown_transport" => 3
        }
      )
    )

    {:ok, view, _html} =
      open_live(log_in_user(ctx.conn, operator), ~p"/efficiency?project_id=#{ctx.project.id}")

    assert has_element?(view, "#efficiency-project-coverage")
    assert has_element?(view, "#efficiency-scans", "complete")

    assert has_element?(
             view,
             "#efficiency-scans",
             "3 pages · 125 selected requests · 640 selected input positions"
           )

    assert has_element?(view, "#efficiency-scans", "Fixed window:")
    assert has_element?(view, "#efficiency-scans", "2 requests without reconstructed identity")

    assert has_element?(
             view,
             "#efficiency-project-coverage",
             "does not certify an absence of inefficiency"
           )

    assert has_element?(view, "#efficiency-schedule-status", "On.")

    Repo.update!(
      Ecto.Changeset.change(Repo.reload!(scan),
        status: "blocked",
        completed_at: nil,
        last_error: "Current authorization unavailable"
      )
    )

    view |> element("#efficiency-refresh") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-scans", "blocked")
    assert has_element?(view, "#efficiency-scans", "Current authorization unavailable")

    Repo.update!(
      Ecto.Changeset.change(Repo.reload!(scan), status: "running", last_error: "timeout")
    )

    view |> element("#efficiency-refresh") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-scans", "incomplete: last attempt failed")
  end

  test "a current manager turns a project off and on, and a stale page is refused", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)
    conn = log_in_user(ctx.conn, operator)
    path = ~p"/efficiency?project_id=#{ctx.project.id}"
    {:ok, first, _html} = open_live(conn, path)
    {:ok, stale, _html} = open_live(conn, path)
    assert has_element?(first, "#efficiency-schedule-toggle", "Turn off for this project")
    assert has_element?(first, "#efficiency-project-coverage", ":07 UTC each hour")
    assert has_element?(first, "#efficiency-project-coverage", "02:17 UTC")

    first |> form("#efficiency-schedule") |> render_submit()
    render_async(first, 5_000)
    assert has_element?(first, "#efficiency-schedule-status", "turned it off for this project")
    assert has_element?(first, "#efficiency-schedule-toggle", "Turn on for this project")
    refute has_element?(first, "#efficiency-project-coverage", "checked hourly")
    # Without its key the panel would close each time the page reloads its data.
    assert has_element?(first, "details#efficiency-project-coverage[data-disclosure-key]")

    assert {:ok, %{schedule: %{enabled: false}, detection: :project_off, scans: []}} =
             Efficiency.coverage(caller, ctx.project.id)

    stale |> form("#efficiency-schedule") |> render_submit()
    assert has_element?(stale, "#efficiency-error", "Another change updated this project")

    first |> form("#efficiency-schedule") |> render_submit()
    render_async(first, 5_000)
    assert has_element?(first, "#efficiency-schedule-status", "On.")

    assert {:ok, %{schedule: %{enabled: true}, scans: [_ | _]}} =
             Efficiency.coverage(caller, ctx.project.id)
  end

  test "self readers cannot inspect project coverage or forge recurring scan changes", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)
    {:ok, _job} = Efficiency.enqueue(caller, ctx.project.id)
    {:ok, view, _html} = open_live(ctx.conn, ~p"/efficiency?project_id=#{ctx.project.id}")
    assert has_element?(view, "#efficiency-coverage-withheld")
    refute has_element?(view, "#efficiency-project-coverage")
    refute has_element?(view, "#efficiency-scans")
    refute has_element?(view, "#efficiency-schedule")

    render_submit(view, "schedule", %{
      "schedule" => %{"enabled" => "true", "expected_revision" => "0"}
    })

    assert has_element?(
             view,
             "#efficiency-error",
             "needs permission to configure this project"
           )

    assert {:ok, %{schedule: nil}} = Efficiency.coverage(caller, ctx.project.id)
    assert {:error, :forbidden} = Efficiency.coverage(Access.scope(ctx.user), ctx.project.id)
  end

  test "detection outlives the grant of the person who turned it on", ctx do
    custodian = user_fixture(%{role: "member"})

    grant =
      Repo.insert!(%AccessGrant{
        user_id: custodian.id,
        project_id: ctx.project.id,
        role: "project_admin"
      })

    path = ~p"/efficiency?project_id=#{ctx.project.id}"
    {:ok, view, _html} = open_live(log_in_user(ctx.conn, custodian), path)
    # Configuring a project does not open other people's findings or scans.
    assert has_element?(view, "#efficiency-schedule-toggle")
    assert has_element?(view, "#efficiency-scans-withheld")

    assert {:ok, _} =
             Efficiency.configure_schedule(Access.scope(custodian), ctx.project.id, enabled: true)

    Repo.delete!(grant)
    {:ok, view, _html} = open_live(log_in_user(ctx.conn, user_fixture()), path)
    assert has_element?(view, "#efficiency-schedule-status", "On.")
    assert has_element?(view, "#efficiency-schedule-toggle", "Turn off for this project")
  end

  test "the page says why a project is not analyzed", ctx do
    operator = user_fixture()
    path = ~p"/efficiency?project_id=#{ctx.project.id}"
    source = Ixway.SettingsFixtures.preserve_cached_settings(["efficiency.detection"])
    {:ok, _} = Settings.put("efficiency.detection", "selected", nil, source)
    {:ok, view, _html} = open_live(log_in_user(ctx.conn, operator), path)

    assert has_element?(
             view,
             "#efficiency-schedule-status",
             "only the projects somebody turns on"
           )

    assert has_element?(view, "#efficiency-schedule-toggle", "Turn on for this project")
    assert has_element?(view, "#efficiency-scan[disabled]")

    Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.project), privacy_mode: true))
    view |> element("#efficiency-refresh") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-schedule-status", "privacy mode")
    refute has_element?(view, "#efficiency-schedule-toggle")
  end

  test "only organization-wide readers are told about shared patterns", ctx do
    {:ok, owner, _html} = open_live(log_in_user(ctx.conn, user_fixture()), ~p"/efficiency")
    assert has_element?(owner, "#efficiency-shared-empty")

    {:ok, member, _html} = open_live(ctx.conn, ~p"/efficiency")
    refute has_element?(member, "#efficiency-shared")
    refute render(member) =~ "Shared across people"
  end

  test "full project analysts can read coverage without schedule management controls", ctx do
    analyst = user_fixture(%{role: "analyst", people_read: false, content_read: false})

    Repo.insert!(%AccessGrant{
      user_id: analyst.id,
      project_id: ctx.project.id,
      role: "analyst",
      people_read: true
    })

    {:ok, view, _html} =
      open_live(log_in_user(ctx.conn, analyst), ~p"/efficiency?project_id=#{ctx.project.id}")

    assert has_element?(view, "#efficiency-project-coverage")
    assert has_element?(view, "#efficiency-scans-empty")
    refute has_element?(view, "#efficiency-schedule")
  end

  test "finding library distinguishes the three pilot detectors from all nine definitions", ctx do
    {:ok, view, _html} = open_live(ctx.conn, ~p"/efficiency/library")
    assert has_element?(view, "#efficiency-library")

    assert view
           |> element("#efficiency-definitions")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("article")
           |> Enum.count() == 9

    assert has_element?(
             view,
             "article[id='definition-ixway.tool_result_replay-0.2.0']",
             "Pilot detector"
           )

    assert has_element?(
             view,
             "article[id='definition-ixway.tool_definition_exposure-0.1.0']",
             "Pilot detector"
           )

    assert has_element?(
             view,
             "article[id='definition-ixway.retry_streak-0.1.0']",
             "Pilot detector"
           )

    for type <- ~w(suspected_loop cache_prefix_churn repeated_call) do
      assert has_element?(
               view,
               "article[id='definition-ixway.#{type}-0.1.0']",
               "Definition only"
             )
    end

    assert has_element?(
             view,
             "article[id='definition-ixway.tool_result_replay-0.2.0']",
             "Skill instructions intentionally retained"
           )

    assert has_element?(
             view,
             "article[id='definition-ixway.tool_result_replay-0.2.0']",
             "at least 16 KiB"
           )

    assert has_element?(
             view,
             "article[id='definition-ixway.tool_result_replay-0.2.0']",
             "Shorten the result at the source"
           )

    refute has_element?(view, "article[id='definition-ixway.tool_result_replay-0.1.0']")
  end

  test "the frame renders at once and the findings hold skeletons until the read lands", ctx do
    {:ok, view, html} = live(ctx.conn, ~p"/efficiency?project_id=#{ctx.project.id}")

    # The first render is the static one, taken before any read has run.
    assert html =~ "About efficiency findings"
    assert html =~ ~s(id="efficiency-filter")
    assert html =~ ~s(id="efficiency-loading")
    refute html =~ ~s(id="efficiency-findings-table")
    refute html =~ ~s(id="efficiency-empty")

    render_async(view, 5_000)

    refute has_element?(view, "#efficiency-loading")
    assert has_element?(view, "#efficiency-empty.ix-empty")
    refute has_element?(view, "#efficiency-findings-table")
  end

  test "a read for an earlier filter does not overwrite a newer one", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/efficiency?status=open")
    render_patch(view, ~p"/efficiency?status=resolved")
    render_async(view, 5_000)

    assert view
           |> element("#efficiency-filter select[name='filter[status][]'] option[selected]")
           |> render() =~ "Resolved"

    refute has_element?(view, "#efficiency-loading")
  end

  test "invalid finding IDs fail closed on the scoped page", ctx do
    {:ok, view, _html} = open_live(ctx.conn, "/efficiency/not-a-uuid")
    assert has_element?(view, "#efficiency-error", "unavailable")
    refute has_element?(view, "#efficiency-detail")
    refute has_element?(view, "#efficiency-review")
  end

  test "revocation withdraws the held page before the next callback", ctx do
    {:ok, view, _html} = open_live(ctx.conn, ~p"/efficiency")
    Repo.delete!(ctx.grant)
    send(view.pid, {:access_changed, ctx.user.id, 2})
    assert_redirect(view, ~p"/me")
  end

  describe "evidence-first findings" do
    setup do
      {:ok, _} = Settings.put("insights.individual_narratives", true)
      operator = user_fixture()
      caller = Access.scope(operator)
      corpus = EfficiencyFixtures.seed(caller: caller, tool: "skill", capture: true)

      {:ok, run} =
        Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

      %{operator: operator, caller: caller, corpus: corpus, finding_id: hd(run.finding_ids)}
    end

    test "the retained excerpt is open without a click, above the occurrences", ctx do
      {:ok, view, html} =
        open_live(log_in_user(ctx.conn, ctx.operator), ~p"/efficiency/#{ctx.finding_id}")

      assert has_element?(view, "#efficiency-evidence pre", "Required reference material.")
      refute has_element?(view, "#efficiency-read-result")

      {evidence_at, _} = :binary.match(html, "efficiency-evidence")
      {table_at, _} = :binary.match(html, "efficiency-occurrences")
      assert evidence_at < table_at
    end

    test "every occurrence row drills to its session and tool call, and to its request", ctx do
      {:ok, view, _} =
        open_live(log_in_user(ctx.conn, ctx.operator), ~p"/efficiency/#{ctx.finding_id}")

      {:ok, detail} = Efficiency.get(ctx.caller, ctx.finding_id)
      assert length(detail.occurrences) == 4

      for occurrence <- detail.occurrences do
        row = ".masu-row:has(#efficiency-occurrences-row-#{occurrence.id})"
        assert occurrence.tool_call_id
        assert has_element?(view, row, "skill")

        assert has_element?(
                 view,
                 "#{row} a[data-row-link][href*='/sessions/#{occurrence.session_id}'][href*='call=#{occurrence.tool_call_id}']"
               )

        assert has_element?(view, "#{row} a[href*='/requests/#{occurrence.request_id}']")
      end
    end

    # An occurrence opens its session and request only where those pages
    # admit the reader. The finding is about the reader's own key, but one
    # session also holds someone else's request, so its page refuses them.
    test "a session shared with someone else is not offered to the finding's owner", ctx do
      operator = Repo.update!(Ecto.Changeset.change(ctx.operator, content_read: false))
      refute AccessPolicy.full_dashboard?(Scope.for_user(operator))

      {:ok, detail} = Efficiency.get(ctx.caller, ctx.finding_id)
      [shared | _] = detail.occurrences
      other = MyUsageFixtures.person(ctx.corpus.project)

      Repo.update_all(
        from(r in RequestRecord, where: r.id == ^hd(other.ids)),
        set: [derived_session_id: shared.session_id]
      )

      {:ok, view, _} =
        open_live(log_in_user(ctx.conn, operator), ~p"/efficiency/#{ctx.finding_id}")

      row = ".masu-row:has(#efficiency-occurrences-row-#{shared.id})"
      assert has_element?(view, row)
      refute has_element?(view, "#{row} a[href*='/sessions/']")
      assert has_element?(view, "#{row} a[href*='/requests/#{shared.request_id}']")
    end

    test "the type filter narrows the list from the URL", ctx do
      conn = log_in_user(ctx.conn, ctx.operator)
      project = ctx.corpus.project.id

      {:ok, view, _} =
        open_live(conn, ~p"/efficiency?project_id=#{project}&type=ixway.tool_result_replay")

      assert has_element?(view, "#efficiency-findings a[href^='/efficiency?issue=']")

      {:ok, other, _} =
        open_live(conn, ~p"/efficiency?project_id=#{project}&type=ixway.retry_streak")

      refute has_element?(other, "#efficiency-findings a[href^='/efficiency?issue=']")
      assert has_element?(other, "#efficiency-empty")
    end

    test "By type bars and rows drill to the list for that type", ctx do
      {:ok, view, _} =
        open_live(
          log_in_user(ctx.conn, ctx.operator),
          ~p"/efficiency?project_id=#{ctx.corpus.project.id}"
        )

      href = "/efficiency?project_id=#{ctx.corpus.project.id}&type=ixway.tool_result_replay"

      assert has_element?(view, "#findings-by-type-plot a[href='#{href}']")

      assert has_element?(
               view,
               "#findings-by-type-rows-row-ixway\\.tool_result_replay a[href='#{href}']"
             )
    end

    test "the person filter is offered to people readers and narrows by owner", ctx do
      {:ok, person} = Ixway.Org.create_principal(%{kind: "human", display_name: "Ada Owner"})
      {:ok, _} = Ixway.Org.link_account(ctx.caller, person.id, ctx.operator.id)
      {:ok, other} = Ixway.Org.create_principal(%{kind: "human", display_name: "Someone Else"})
      project = ctx.corpus.project.id
      conn = log_in_user(ctx.conn, ctx.operator)

      {:ok, view, _} = open_live(conn, ~p"/efficiency?project_id=#{project}")
      assert has_element?(view, "#efficiency-filter select[name='filter[principal][]']")
      assert has_element?(view, "#efficiency-findings-table", "Ada Owner")

      {:ok, mine, _} =
        open_live(conn, ~p"/efficiency?project_id=#{project}&principal=#{person.id}")

      assert has_element?(mine, "#efficiency-findings a[href^='/efficiency?issue=']")

      {:ok, theirs, _} =
        open_live(conn, ~p"/efficiency?project_id=#{project}&principal=#{other.id}")

      refute has_element?(theirs, "#efficiency-findings a[href^='/efficiency?issue=']")

      {:ok, shared, _} =
        open_live(conn, ~p"/efficiency?project_id=#{project}&principal=service")

      refute has_element?(shared, "#efficiency-findings a[href^='/efficiency?issue=']")
    end

    test "an own-only reader is not offered the person filter", ctx do
      member = ctx.user
      member_caller = Access.scope(member)

      corpus =
        EfficiencyFixtures.seed(project: ctx.project, caller: member_caller, capture: true)

      {:ok, _} =
        Efficiency.analyze(Access.scope(ctx.operator), corpus.project.id,
          since: corpus.since,
          until: corpus.until
        )

      {:ok, view, _} = open_live(ctx.conn, ~p"/efficiency?project_id=#{ctx.project.id}")
      assert has_element?(view, "#efficiency-filter")
      refute has_element?(view, "#efficiency-filter select[name='filter[principal][]']")
    end
  end

  describe "the list's window" do
    # One finding, last seen three days ago: inside 7d and 30d, outside 24h.
    setup ctx do
      caller = Access.scope(user_fixture())
      since = DateTime.add(DateTime.utc_now(), -3, :day)
      corpus = EfficiencyFixtures.seed(caller: caller, since: since)

      {:ok, _} =
        Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

      %{conn: log_in_user(ctx.conn, caller.user), corpus: corpus}
    end

    test "with no window the list reads the 30 retained days, as before", ctx do
      {:ok, view, _} = open_live(ctx.conn, ~p"/efficiency?project_id=#{ctx.corpus.project.id}")
      assert has_element?(view, "p.page-scope", "30d")
      assert has_element?(view, "p.page-scope", "1 finding")
      assert has_element?(view, "#efficiency-window-month[checked]")
      assert has_element?(view, "#findings-stat-findings", "1")
    end

    test "a preset writes the window to the URL and narrows the findings", ctx do
      project = ctx.corpus.project.id
      {:ok, view, _} = open_live(ctx.conn, ~p"/efficiency?project_id=#{project}")

      view
      |> form("#efficiency-filter")
      |> render_change(%{"_target" => ["window"], "window" => "day"})

      assert_patch(view, ~p"/efficiency?project_id=#{project}&window=day")
      render_async(view, 5_000)
      assert has_element?(view, "p.page-scope", "24h")
      assert has_element?(view, "#efficiency-window-day[checked]")
      assert has_element?(view, "#efficiency-empty")
      refute has_element?(view, "#findings-overview")

      {:ok, week, _} = open_live(ctx.conn, ~p"/efficiency?project_id=#{project}&window=week")
      assert has_element?(week, "p.page-scope", "7d")
      assert has_element?(week, "#findings-stat-findings", "1")

      # The by-type drill keeps the chosen window.
      assert has_element?(week, "#findings-by-type-plot a[href*='window=week']")
    end

    test "an unreadable window, or one past retention, reads the default", ctx do
      project = ctx.corpus.project.id

      for window <- ["fortnight", "quarter", "all"] do
        {:ok, view, _} =
          open_live(ctx.conn, ~p"/efficiency?project_id=#{project}&window=#{window}")

        assert has_element?(view, "p.page-scope", "30d")
        assert has_element?(view, "#efficiency-window-month[checked]")
        refute has_element?(view, "#efficiency-window-#{window}")
        assert has_element?(view, "#findings-stat-findings", "1")
      end
    end

    test "only the presets the retained days can answer are offered", ctx do
      {:ok, view, _} = open_live(ctx.conn, ~p"/efficiency")

      for window <- ~w(day week month),
          do: assert(has_element?(view, "#efficiency-window-#{window}"))

      refute has_element?(view, "#efficiency-window-quarter")
    end
  end

  # The page reads off the mount in a task; `render_async/1` waits for it.

  defp price_and_count(corpus) do
    hashes =
      corpus.ids |> Enum.flat_map(&Sequence.input_blocks/1) |> Enum.map(& &1.hash) |> Enum.uniq()

    Repo.update_all(from(b in "content_blocks", where: b.hash in ^hashes),
      set: [token_len: 100, tokenizer: "owner/tokenizer@012345abcdef"]
    )

    Enum.each(corpus.ids, fn id ->
      tokens = length(Sequence.input_blocks(id)) * 100

      lines = [
        %{
          "usage_type" => "input",
          "tokens" => tokens,
          "usd" => "0.10",
          "row_id" => Ecto.UUID.generate()
        },
        %{
          "usage_type" => "output",
          "tokens" => 50,
          "usd" => "0.20",
          "row_id" => Ecto.UUID.generate()
        }
      ]

      Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
        set: [
          total_input_tokens: tokens,
          usage: %{
            "input_tokens" => tokens,
            "input_includes_cached" => false,
            "usage_complete" => true
          },
          cost_usd: Decimal.new("0.30"),
          cost_provenance: "catalog",
          cost_line_items: lines,
          unpriced: false
        ]
      )
    end)
  end
end
