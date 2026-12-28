defmodule IxwayWeb.EfficiencyReviewTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import IxwayWeb.EfficiencyLiveFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Efficiency, EfficiencyFixtures, Repo}
  alias Ixway.Efficiency.{Finding, Occurrence}
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Operator.Settings

  setup [:project_access, :restore_narratives]

  test "populated review loop shows bounded evidence and preserves dismissal on refresh", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed(tool: "skill", capture: true)

    assert {:ok, _} =
             Efficiency.analyze(caller, corpus.project.id,
               since: corpus.since,
               until: corpus.until
             )

    assert {:ok, [finding]} = Efficiency.list(caller, project_id: corpus.project.id)
    conn = log_in_user(ctx.conn, operator)

    {:ok, index, _} = open_live(conn, ~p"/efficiency?project_id=#{corpus.project.id}")

    assert has_element?(
             index,
             "#efficiency-findings a[href='/efficiency?issue=#{finding.issue_id}&via=efficiency']",
             "Shared project work"
           )

    # The generic recommendation title heads the group; the row names its subject.
    assert has_element?(
             index,
             "#efficiency-findings tr[id^=efficiency-group-]",
             "Review tool results retained in conversation history"
           )

    refute has_element?(
             index,
             "#efficiency-findings a[href^='/efficiency?issue=']",
             "Review tool results retained in conversation history"
           )

    assert has_element?(index, "[data-page-ask-context]")

    refute has_element?(index, "#efficiency-empty")

    assert has_element?(
             index,
             "#efficiency-findings td:nth-child(3)",
             "4 requests"
           )

    assert has_element?(
             index,
             "#efficiency-findings-table th[scope='col']",
             "Est. token exposure"
           )

    assert has_element?(
             index,
             "#efficiency-findings-table caption",
             "Token exposure estimates the stored representation locally"
           )

    assert has_element?(
             index,
             "#efficiency-findings .efficiency-issue-exposure",
             "—"
           )

    refute has_element?(index, "#efficiency-findings", "ixway.tool_result_replay")
    assert has_element?(index, "details#efficiency-project-coverage:not([open])")

    {:ok, view, _} = open_live(conn, ~p"/efficiency/#{finding.id}")
    assert has_element?(view, "#efficiency-confidence", "Avoidability")
    assert has_element?(view, "#efficiency-metrics", "—")
    assert has_element?(view, "#efficiency-explanation", "Requests")
    assert has_element?(view, "#efficiency-explanation", "does not mean the tool ran")
    assert has_element?(view, "#efficiency-tools", "skill")
    assert has_element?(view, "#efficiency-guidance", "Large references and skill instructions")
    # Shortening at the source is cache-neutral; trimming history later is not.
    assert has_element?(view, "#efficiency-guidance", "at the source")
    assert has_element?(view, "#efficiency-guidance", "invalidates the cached prefix")
    refute has_element?(view, "#efficiency-guidance", "fewer turns")
    assert has_element?(view, "details#efficiency-measurements:not([open])")
    assert has_element?(view, "details#efficiency-provenance:not([open])")
    assert has_element?(view, "#efficiency-no-comparison")
    assert has_element?(view, "#efficiency-compare button[disabled]")

    assert has_element?(
             view,
             "#efficiency-execution-provenance-1",
             "First discovered in submitted history"
           )

    assert has_element?(view, "#efficiency-execution-provenance-1", "discovery, not execution")

    assert view
           |> element("#efficiency-occurrences")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(".masu-body .masu-row")
           |> Enum.count() == 4

    {:ok, detail} = Efficiency.get(caller, finding.id)
    occurrence = hd(detail.occurrences)

    view
    |> element(".masu-row:has(#efficiency-occurrences-row-#{occurrence.id}) button")
    |> render_click()

    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-evidence pre", "Required reference material.")
    assert has_element?(view, "#efficiency-evidence", "Result included in the request at")
    assert has_element?(view, "#efficiency-evidence", "per copy")
    refute view |> element("#efficiency-evidence pre") |> render() =~ "tool_use_id"
    refute render(view) =~ "block_hash"
    refute render(view) =~ "digest_hash"

    view
    |> form("#efficiency-review",
      review: %{
        status: "dismissed",
        rationale: "Required skill instructions throughout this task",
        remediation_ref: ""
      }
    )
    |> render_submit()

    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-review-history", "Required skill instructions")
    assert has_element?(view, "#efficiency-detail", "dismissed")

    assert {:ok, _} =
             Efficiency.analyze(caller, corpus.project.id,
               since: corpus.since,
               until: corpus.until
             )

    {:ok, reloaded, _} = open_live(conn, ~p"/efficiency/#{finding.id}")
    assert has_element?(reloaded, "#efficiency-detail", "dismissed")
    assert has_element?(reloaded, "#efficiency-review-history", "Required skill instructions")
  end

  test "related results share one recommendation, a unified review and drilldown examples", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    operator = user_fixture()
    caller = Access.scope(operator)
    first = EfficiencyFixtures.seed(since: DateTime.add(DateTime.utc_now(), -600))

    second =
      EfficiencyFixtures.seed(
        project: first.project,
        key: first.key,
        since: DateTime.add(DateTime.utc_now(), -300),
        text: String.duplicate("Another required reference. ", 900)
      )

    {:ok, _} =
      Efficiency.analyze(caller, first.project.id, since: first.since, until: second.until)

    {:ok, [issue]} = Efficiency.issues(caller, project_id: first.project.id)
    {:ok, detail} = Efficiency.issue(caller, issue.id)
    assert length(detail.examples) == 2
    example = hd(detail.examples)
    conn = log_in_user(ctx.conn, operator)

    {:ok, inbox, _} = open_live(conn, ~p"/efficiency?project_id=#{first.project.id}")

    assert inbox
           |> element("#efficiency-findings-table")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("tbody tr[id^=findings-]")
           |> Enum.count() == 1

    assert has_element?(
             inbox,
             "#efficiency-findings td:nth-child(3)",
             "8 requests"
           )

    assert has_element?(inbox, "a[href='/efficiency?issue=#{issue.id}&via=efficiency']")

    assert has_element?(
             inbox,
             "table#efficiency-findings-table tbody#efficiency-findings[phx-update='stream']"
           )

    assert has_element?(inbox, "#efficiency-findings td:nth-child(3)", "2 findings")
    assert has_element?(inbox, "#efficiency-findings-table th[scope='col']", "Review")

    {:ok, view, _} = open_live(conn, ~p"/efficiency?issue=#{issue.id}")
    {:ok, stale, _} = open_live(conn, ~p"/efficiency?issue=#{issue.id}")
    refute has_element?(view, "#efficiency-list")
    assert has_element?(view, "#efficiency-issue-measurements", "—")
    assert has_element?(view, "header > #efficiency-issue-exposure", "Estimated token exposure")
    assert has_element?(view, "header > #efficiency-issue-exposure", "—")
    refute has_element?(view, "details #efficiency-issue-exposure")

    assert has_element?(
             view,
             "#efficiency-issue-measurements",
             "does not identify the app, harness or person"
           )

    assert has_element?(
             view,
             "#efficiency-issue-examples a[href='/efficiency/#{example.id}?via=efficiency']",
             "Tool result carried forward"
           )

    assert has_element?(
             view,
             "#efficiency-issue-examples [role=columnheader]",
             "Est. token exposure"
           )

    example_row = ".masu-row:has([id='efficiency-issue-examples-row-#{example.id}'])"
    assert has_element?(view, "#{example_row} [role=gridcell][aria-colindex='2']", "4")
    assert has_element?(view, "#{example_row} [role=gridcell][aria-colindex='3']", "KiB")
    assert has_element?(view, "#{example_row} [role=gridcell][aria-colindex='5']", "First:")
    assert has_element?(view, "#{example_row} [role=gridcell][aria-colindex='6']", "open")
    assert has_element?(view, "#efficiency-issue-examples [role=columnheader]", "Review")
    refute has_element?(view, "#efficiency-issue-examples [role=columnheader]", "Status")

    assert has_element?(view, "#efficiency-issue-review", "does not certify savings")

    view
    |> form("#efficiency-issue-review",
      issue_review: %{status: "dismissed", rationale: "Both references were necessary"}
    )
    |> render_submit()

    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-issue-state", "dismissed")

    assert has_element?(
             view,
             "#efficiency-issue-review-history",
             "Both references were necessary"
           )

    {:ok, unchanged} = Efficiency.get(caller, example.id)
    assert unchanged.finding.review_state == "open"

    stale
    |> form("#efficiency-issue-review",
      issue_review: %{status: "resolved", rationale: "Stale decision"}
    )
    |> render_submit()

    assert has_element?(stale, "#efficiency-error", "Another review or new evidence changed")
    refute has_element?(stale, "#efficiency-issue-detail")
    assert has_element?(stale, "#efficiency-reload-issue")

    render_submit(stale, "issue_review", %{
      "issue_review" => %{"status" => "resolved", "rationale" => "Retry without reload"}
    })

    {:ok, still_dismissed} = Efficiency.issue(caller, issue.id)
    assert still_dismissed.issue.review_state == "dismissed"
    stale |> element("#efficiency-reload-issue") |> render_click()
    render_async(stale, 5_000)
    assert has_element?(stale, "#efficiency-issue-detail")

    {:ok, child, _} = open_live(conn, ~p"/efficiency/#{example.id}")

    assert has_element?(
             child,
             "#efficiency-parent-recommendation[href='/efficiency?issue=#{issue.id}&via=efficiency']"
           )

    assert has_element?(child, "#efficiency-detail", "A smaller input does not establish")

    third =
      EfficiencyFixtures.seed(
        project: first.project,
        key: first.key,
        text: String.duplicate("New reference after review. ", 900)
      )

    {:ok, _} =
      Efficiency.analyze(caller, first.project.id, since: first.since, until: third.until)

    {:ok, changed, _} = open_live(conn, ~p"/efficiency?issue=#{issue.id}")
    assert has_element?(changed, "#efficiency-issue-state", "dismissed")

    assert has_element?(
             changed,
             "#efficiency-issue-evidence-changed",
             "Evidence changed since this review"
           )

    assert has_element?(
             changed,
             "#efficiency-issue-review-history",
             "Both references were necessary"
           )
  end

  test "a rejected parent review clears previously visible notes and requires explicit reload",
       ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed()

    {:ok, _} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    {:ok, [issue]} = Efficiency.issues(caller, project_id: corpus.project.id)
    {:ok, detail} = Efficiency.issue(caller, issue.id)

    {:ok, _} =
      Efficiency.review_issue(caller, issue.id, %{
        expected_revision: 0,
        evidence_revision: detail.review_evidence_revision,
        status: "reviewed",
        rationale: "PRIVATE PRIOR GROUP REVIEW"
      })

    {:ok, view, _} = open_live(log_in_user(ctx.conn, operator), ~p"/efficiency?issue=#{issue.id}")
    assert has_element?(view, "#efficiency-issue-review-history", "PRIVATE PRIOR GROUP REVIEW")

    expire_evidence(corpus.ids)

    render_submit(view, "issue_review", %{
      "issue_review" => %{"expected_revision" => "1", "status" => "reviewed", "rationale" => ""}
    })

    refute render(view) =~ "PRIVATE PRIOR GROUP REVIEW"
    refute has_element?(view, "#efficiency-issue-detail")
    assert has_element?(view, "#efficiency-reload-issue")
    view |> element("#efficiency-reload-issue") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-issue-review-history", "withheld")
    refute render(view) =~ "PRIVATE PRIOR GROUP REVIEW"
  end

  test "a bounded example list discloses its limit without inflating combined request counts",
       ctx do
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed()

    {:ok, run} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    [id] = run.finding_ids
    finding = Repo.get!(Finding, id)
    occurrences = Repo.all(from o in Occurrence, where: o.finding_id == ^id)

    for _ <- 1..50 do
      fields =
        finding
        |> Map.take(Finding.__schema__(:fields))
        |> Map.merge(%{id: Ecto.UUID.generate(), group_key: Ecto.UUID.generate()})

      copy = Repo.insert!(struct!(Finding, fields))

      Enum.each(occurrences, fn occurrence ->
        fields =
          occurrence
          |> Map.take(Occurrence.__schema__(:fields))
          |> Map.merge(%{id: Ecto.UUID.generate(), finding_id: copy.id})

        Repo.insert!(struct!(Occurrence, fields))
      end)
    end

    {:ok, view, _} =
      open_live(log_in_user(ctx.conn, operator), ~p"/efficiency?issue=#{finding.issue_id}")

    assert has_element?(
             view,
             "#efficiency-issue-examples-coverage",
             "Showing 50 of 51 supporting findings"
           )

    assert has_element?(view, "#efficiency-issue-examples-limited", "findings list is limited")

    assert has_element?(
             view,
             "#efficiency-issue-detail",
             "51 supporting findings across 4 distinct model requests"
           )

    assert has_element?(view, "#efficiency-issue-review")

    grid = IxwayWeb.GridHelpers.grid_id(view, "efficiency-issue-examples")
    assert Masu.Test.total(view, grid) == 50
    assert length(IxwayWeb.GridHelpers.page_rows(view, "efficiency-issue-examples")) == 25
  end

  test "lost request evidence shows partial grouped totals and blocks a unified review", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed()

    {:ok, _} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    {:ok, [issue]} = Efficiency.issues(caller, project_id: corpus.project.id)
    request_id = corpus.ids |> List.last() |> Ecto.UUID.dump!()
    Sequence.release([request_id])
    Repo.delete_all(from r in "gateway_requests", where: r.id == ^request_id)

    {:ok, view, _} = open_live(log_in_user(ctx.conn, operator), ~p"/efficiency?issue=#{issue.id}")

    assert has_element?(
             view,
             "#efficiency-issue-partial",
             "only retained findings within your current access"
           )

    assert has_element?(view, "#efficiency-issue-detail", "3 distinct model requests")
    assert has_element?(view, "#efficiency-issue-measurements", "—")

    assert has_element?(
             view,
             "#efficiency-issue-exposure + #efficiency-issue-partial",
             "Partial evidence"
           )

    assert has_element?(view, "#efficiency-issue-review-unavailable")
    refute has_element?(view, "#efficiency-issue-review")
  end

  test "scoped issue review hides notes and rejects another project's parent", ctx do
    caller = Access.scope(ctx.user)
    corpus = EfficiencyFixtures.seed(project: ctx.project, caller: caller)

    {:ok, _} =
      Efficiency.analyze(owner(), corpus.project.id, since: corpus.since, until: corpus.until)

    {:ok, [issue]} = Efficiency.issues(caller, project_id: corpus.project.id)
    {:ok, detail} = Efficiency.issue(caller, issue.id)

    {:ok, _} =
      Efficiency.review_issue(caller, issue.id, %{
        expected_revision: issue.review_revision,
        evidence_revision: detail.review_evidence_revision,
        status: "reviewed",
        rationale: "PRIVATE GROUP NOTES",
        remediation_ref: "PRIVATE CHANGE"
      })

    {:ok, view, html} = open_live(ctx.conn, ~p"/efficiency?issue=#{issue.id}")
    assert has_element?(view, "#efficiency-issue-scope", "Individual work")
    assert has_element?(view, "#efficiency-issue-review-history", "withheld")
    refute html =~ "PRIVATE GROUP NOTES"
    refute html =~ "PRIVATE CHANGE"

    operator = user_fixture()
    owner = Access.scope(operator)
    hidden = EfficiencyFixtures.seed(project: ctx.hidden)

    {:ok, _} =
      Efficiency.analyze(owner, hidden.project.id, since: hidden.since, until: hidden.until)

    {:ok, [secret]} = Efficiency.issues(owner, project_id: hidden.project.id)
    {:ok, blocked, html} = open_live(ctx.conn, ~p"/efficiency?issue=#{secret.id}")
    assert has_element?(blocked, "#efficiency-error", "unavailable")
    refute html =~ "Required reference material."

    render_submit(blocked, "issue_review", %{
      "issue_review" => %{"status" => "resolved", "rationale" => "Forged"}
    })

    {:ok, current} = Efficiency.issue(owner, secret.id)
    assert current.issue.review_state == "open"
  end

  test "library improvement prompts require a click and offer manual copy with explicit clearing",
       ctx do
    {:ok, view, _} = open_live(ctx.conn, ~p"/efficiency/library")
    button = "[id='prompt-type-ixway.tool_result_replay']"
    refute has_element?(view, "#efficiency-prompt-preview")
    refute has_element?(view, "#efficiency-improvement-prompt-copy")
    view |> element(button) |> render_click()
    assert has_element?(view, "#efficiency-prompt-preview", "Review the prompt")
    assert has_element?(view, "#efficiency-improvement-prompt-value")

    assert has_element?(
             view,
             "#efficiency-improvement-prompt-copy[data-copy-target='efficiency-improvement-prompt-value'][phx-hook]",
             "Copy"
           )

    refute has_element?(view, "#efficiency-improvement-prompt-copy[phx-click]")
    view |> element("#efficiency-dismiss-prompt") |> render_click()
    refute has_element?(view, "#efficiency-prompt-preview")

    view |> element(button) |> render_click()

    render_click(view, "preview_prompt", %{
      "kind" => "unknown-kind",
      "id" => "ixway.tool_result_replay"
    })

    assert has_element?(view, "#efficiency-error", "improvement prompt is unavailable")
    refute has_element?(view, "#efficiency-prompt-preview")

    view |> element(button) |> render_click()
    render_click(view, "preview_prompt", %{"kind" => "type"})
    refute has_element?(view, "#efficiency-prompt-preview")

    view |> element(button) |> render_click()
    render_patch(view, ~p"/efficiency")
    refute has_element?(view, "#efficiency-prompt-preview")
  end

  test "issue and example prompt previews support metadata-only readers and clear on navigation",
       ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", false)
    operator = user_fixture(%{content_read: false, export_aggregate: true})
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed()

    {:ok, run} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    [id] = run.finding_ids
    {:ok, finding} = Efficiency.get(caller, id)

    {:ok, view, _} =
      open_live(
        log_in_user(ctx.conn, operator),
        ~p"/efficiency?issue=#{finding.finding.issue_id}"
      )

    refute has_element?(view, "#efficiency-prompt-preview")
    view |> element("#efficiency-issue-prompt") |> render_click()
    assert has_element?(view, "#efficiency-improvement-prompt-value")
    refute render(view) =~ "Required reference material."

    render_patch(view, ~p"/efficiency/#{id}")
    render_async(view, 5_000)
    refute has_element?(view, "#efficiency-prompt-preview")
    assert has_element?(view, "#efficiency-metadata-only")
    # Withheld by policy is not the same fact as not retained.
    assert has_element?(view, "#efficiency-metadata-only", "Hidden by policy")
    view |> element("#efficiency-finding-prompt") |> render_click()
    assert has_element?(view, "#efficiency-improvement-prompt-value")
    refute render(view) =~ "Required reference material."
    render_click(view, "unrecognized-event", %{})
    refute has_element?(view, "#efficiency-prompt-preview")

    view |> element("#efficiency-finding-prompt") |> render_click()
    render_patch(view, ~p"/efficiency/not-a-uuid")
    assert has_element?(view, "#efficiency-error", "unavailable")
    refute has_element?(view, "#efficiency-prompt-preview")
  end

  test "populated prompt export denial clears a template and revocation withdraws an allowed preview",
       ctx do
    owner = user_fixture()
    corpus = EfficiencyFixtures.seed()

    {:ok, run} =
      Efficiency.analyze(Access.scope(owner), corpus.project.id,
        since: corpus.since,
        until: corpus.until
      )

    [id] = run.finding_ids
    {:ok, finding} = Efficiency.get(Access.scope(owner), id)
    denied = user_fixture(%{export_aggregate: false})

    {:ok, view, _} =
      open_live(log_in_user(ctx.conn, denied), ~p"/efficiency?issue=#{finding.finding.issue_id}")

    render_click(view, "preview_prompt", %{"kind" => "type", "id" => "ixway.tool_result_replay"})
    assert has_element?(view, "#efficiency-prompt-preview")
    view |> element("#efficiency-issue-prompt") |> render_click()

    assert has_element?(
             view,
             "#efficiency-error",
             "Prompt export is unavailable with your current access"
           )

    refute has_element?(view, "#efficiency-prompt-preview")

    {:ok, allowed, _} = open_live(log_in_user(ctx.conn, owner), ~p"/efficiency/#{id}")
    allowed |> element("#efficiency-finding-prompt") |> render_click()
    assert has_element?(allowed, "#efficiency-prompt-preview")

    Repo.update!(
      Ecto.Changeset.change(owner,
        export_aggregate: false,
        access_version: owner.access_version + 1
      )
    )

    send(allowed.pid, {:access_changed, owner.id, owner.access_version + 1})
    assert_redirect(allowed, ~p"/me")
  end

  test "disabled individual narratives explains the policy even with content permission", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", false)
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed(tool: "private_reference")

    {:ok, run} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    [id] = run.finding_ids
    {:ok, view, html} = open_live(log_in_user(ctx.conn, operator), ~p"/efficiency/#{id}")

    assert has_element?(view, "#efficiency-metadata-only", "individual narratives are disabled")
    assert has_element?(view, "#efficiency-metadata-only", "insights.individual_narratives")

    assert has_element?(
             view,
             "#efficiency-metadata-only",
             "content permission alone does not enable"
           )

    refute has_element?(view, "#efficiency-read-result")
    refute has_element?(view, "#efficiency-tools")
    refute html =~ "private_reference"
    refute html =~ "Required reference material."
  end

  test "retained measurements without a capture explain why the result cannot be opened", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed()

    {:ok, run} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    [id] = run.finding_ids

    Repo.delete_all(
      from c in "raw_captures",
        where: c.gateway_request_id in type(^corpus.ids, {:array, :binary_id})
    )

    {:ok, view, _} = open_live(log_in_user(ctx.conn, operator), ~p"/efficiency/#{id}")

    assert has_element?(view, "#efficiency-explanation", "Requests")

    assert has_element?(
             view,
             "#efficiency-metadata-only",
             "no longer available in retained captures"
           )

    refute has_element?(view, "#efficiency-read-result")
    refute has_element?(view, "#efficiency-occurrences button[phx-click=evidence]")
    assert has_element?(view, "#efficiency-occurrences", "Not retained")
  end

  test "opening expired evidence withdraws a previously displayed result and tool description",
       ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed(tool: "private_reference")

    {:ok, run} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    [id] = run.finding_ids
    {:ok, detail} = Efficiency.get(caller, id)
    occurrence = hd(detail.occurrences)
    {:ok, view, _} = open_live(log_in_user(ctx.conn, operator), ~p"/efficiency/#{id}")
    # The first retained copy is open without a click.
    assert has_element?(view, "#efficiency-evidence pre", "Required reference material.")
    assert has_element?(view, "#efficiency-tools", "private_reference")

    expire_evidence(corpus.ids)

    render_click(view, "evidence", %{"id" => occurrence.id})
    render_async(view, 5_000)

    assert has_element?(view, "#efficiency-error", "Evidence is unavailable")
    assert has_element?(view, "#efficiency-metadata-only", "no longer available")
    refute has_element?(view, "#efficiency-evidence")
    refute has_element?(view, "#efficiency-tools")
    refute has_element?(view, "#efficiency-read-result")
  end

  test "another project's finding and occurrence cannot be reached through forged events", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    operator = user_fixture()
    caller = Access.scope(operator)
    hidden_corpus = EfficiencyFixtures.seed()

    assert {:ok, _} =
             Efficiency.analyze(caller, hidden_corpus.project.id,
               since: hidden_corpus.since,
               until: hidden_corpus.until
             )

    {:ok, [finding]} = Efficiency.list(caller, project_id: hidden_corpus.project.id)
    {:ok, detail} = Efficiency.get(caller, finding.id)
    {:ok, view, html} = open_live(ctx.conn, ~p"/efficiency/#{finding.id}")
    assert has_element?(view, "#efficiency-error", "unavailable")
    refute html =~ "Required reference material."
    render_click(view, "preview_prompt", %{"kind" => "type", "id" => "ixway.tool_result_replay"})
    assert has_element?(view, "#efficiency-prompt-preview")
    render_click(view, "preview_prompt", %{"kind" => "finding", "id" => finding.id})
    refute has_element?(view, "#efficiency-prompt-preview")
    render_click(view, "evidence", %{"id" => hd(detail.occurrences).id})
    refute has_element?(view, "#efficiency-evidence")

    render_submit(view, "review", %{
      "review" => %{"expected_revision" => "0", "status" => "resolved", "rationale" => "Forged"}
    })

    {:ok, unchanged} = Efficiency.get(caller, finding.id)
    assert unchanged.finding.review_state == "open"
  end

  test "stale review revisions do not overwrite the previous decision", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)
    corpus = EfficiencyFixtures.seed()

    {:ok, _} =
      Efficiency.analyze(caller, corpus.project.id, since: corpus.since, until: corpus.until)

    {:ok, [finding]} = Efficiency.list(caller, project_id: corpus.project.id)
    conn = log_in_user(ctx.conn, operator)
    {:ok, first, _} = open_live(conn, ~p"/efficiency/#{finding.id}")
    {:ok, stale, _} = open_live(conn, ~p"/efficiency/#{finding.id}")

    first
    |> form("#efficiency-review",
      review: %{status: "dismissed", rationale: "Necessary reference"}
    )
    |> render_submit()

    stale
    |> form("#efficiency-review", review: %{status: "resolved", rationale: "Stale update"})
    |> render_submit()

    assert has_element?(stale, "#efficiency-error", "Another review changed")
    {:ok, detail} = Efficiency.get(caller, finding.id)
    assert detail.finding.review_state == "dismissed"
    assert length(detail.reviews) == 1
  end

  test "resolution links an intervention and later exposure stays inconclusive", ctx do
    operator = user_fixture()
    caller = Access.scope(operator)
    before = EfficiencyFixtures.seed(since: DateTime.add(DateTime.utc_now(), -600))

    later =
      EfficiencyFixtures.seed(
        project: before.project,
        key: before.key,
        since: DateTime.add(DateTime.utc_now(), -300),
        text: String.duplicate("Narrower but still substantial reference. ", 450)
      )

    {:ok, baseline_run} =
      Efficiency.analyze(caller, before.project.id, since: before.since, until: before.until)

    {:ok, later_run} =
      Efficiency.analyze(caller, later.project.id, since: later.since, until: later.until)

    [baseline_id] = baseline_run.finding_ids
    [later_id] = later_run.finding_ids

    {:ok, view, _html} =
      open_live(log_in_user(ctx.conn, operator), ~p"/efficiency/#{baseline_id}")

    view
    |> form("#efficiency-review",
      review: %{
        status: "resolved",
        rationale: "Scoped range experiment completed",
        remediation_ref: "TASK-EXPERIMENT-12"
      }
    )
    |> render_submit()

    render_async(view, 5_000)

    assert has_element?(
             view,
             "#efficiency-compare select option[value='#{later_id}']",
             "requests"
           )

    refute has_element?(view, "#efficiency-compare input[name='comparison[later_finding_id]']")

    view
    |> form("#efficiency-compare",
      comparison: %{
        later_finding_id: later_id,
        rationale: "Same reference-oriented workflow; outcome review still needed"
      }
    )
    |> render_submit()

    render_async(view, 5_000)

    assert has_element?(view, "#efficiency-comparisons", "inconclusive")
    assert has_element?(view, "#efficiency-comparisons", "Stored bytes per request before")
    assert has_element?(view, "#efficiency-detail", "resolved")
    {:ok, detail} = Efficiency.get(caller, baseline_id)
    assert detail.finding.verification_state == "inconclusive"
    assert detail.finding.metrics["verified_savings_usd"] == nil
  end

  test "personal metadata view withholds review prose and evidence, including forged reads",
       ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    caller = Access.scope(ctx.user)
    corpus = EfficiencyFixtures.seed(project: ctx.project, caller: caller)

    {:ok, run} =
      Efficiency.analyze(owner(), corpus.project.id, since: corpus.since, until: corpus.until)

    [id] = run.finding_ids
    {:ok, finding} = Efficiency.get(caller, id)

    {:ok, _} =
      Efficiency.review(caller, id, %{
        expected_revision: finding.finding.review_revision,
        status: "reviewed",
        rationale: "PRIVATE TASK NARRATIVE",
        remediation_ref: "PRIVATE REMEDIATION"
      })

    {:ok, view, html} = open_live(ctx.conn, ~p"/efficiency/#{id}")
    assert has_element?(view, "#efficiency-metadata-only", "current permissions")
    refute has_element?(view, "#efficiency-read-result")
    refute has_element?(view, "#efficiency-tools")
    refute has_element?(view, "#efficiency-occurrences button[phx-click=evidence]")
    assert has_element?(view, "#efficiency-review-history", "reviewed")
    refute html =~ "PRIVATE TASK NARRATIVE"
    refute html =~ "PRIVATE REMEDIATION"
    refute html =~ "Required reference material."
    render_click(view, "evidence", %{"id" => hd(finding.occurrences).id})
    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-error", "Evidence is unavailable")
    refute has_element?(view, "#efficiency-evidence")
  end

  test "loaded evidence is withdrawn when the project's content permission changes", ctx do
    {:ok, _} = Settings.put("insights.individual_narratives", true)
    grant = Repo.update!(Ecto.Changeset.change(ctx.grant, content_read: true))
    caller = Access.scope(ctx.user)
    corpus = EfficiencyFixtures.seed(project: ctx.project, caller: caller)

    {:ok, run} =
      Efficiency.analyze(owner(), corpus.project.id, since: corpus.since, until: corpus.until)

    [id] = run.finding_ids
    {:ok, detail} = Efficiency.get(caller, id)
    {:ok, view, _html} = open_live(ctx.conn, ~p"/efficiency/#{id}")

    view
    |> element(".masu-row:has(#efficiency-occurrences-row-#{hd(detail.occurrences).id}) button")
    |> render_click()

    render_async(view, 5_000)
    assert has_element?(view, "#efficiency-evidence pre", "Required reference material.")
    Repo.update!(Ecto.Changeset.change(grant, content_read: false))
    send(view.pid, {:access_changed, ctx.user.id, 2})
    assert_redirect(view, ~p"/me")
  end

  test "scoped readers get a project-filtered review inbox without legacy dashboard authority",
       ctx do
    {:ok, view, html} = open_live(ctx.conn, ~p"/efficiency")
    assert page_title(view) == "Findings · ixway"
    assert has_element?(view, "#efficiency-empty", "No findings")

    assert has_element?(
             view,
             "#efficiency-empty",
             "does not establish a clean or full-window result"
           )

    assert has_element?(view, "h1", "Findings")
    refute has_element?(view, "#efficiency-pilot")
    assert has_element?(view, ".ix-info-pop", "does not establish waste")

    assert has_element?(
             view,
             "#efficiency-filter option[value='#{ctx.project.id}']",
             ctx.project.name
           )

    refute html =~ ctx.hidden.name
    refute has_element?(view, "#efficiency-scan")
    assert has_element?(view, "#page-tab-library[href='/efficiency/library']", "Library")
    refute has_element?(view, "a[href='/waste']")
  end

  # Members do not start scans; the organization's detection does.
  defp owner, do: Access.scope(user_fixture())

  # Evidence past its windows: the capture purged and the content forgotten.
  defp expire_evidence(request_ids) do
    Repo.delete_all(
      from c in "raw_captures",
        where: c.gateway_request_id in type(^request_ids, {:array, :binary_id})
    )

    hashes =
      from b in "request_input_blocks",
        where: b.gateway_request_id in type(^request_ids, {:array, :binary_id}),
        select: b.block_hash

    Repo.update_all(from(c in "content_blocks", where: c.hash in subquery(hashes)),
      set: [content_forgotten_at: NaiveDateTime.utc_now()]
    )
  end
end
