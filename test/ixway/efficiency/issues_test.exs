defmodule Ixway.Efficiency.IssuesTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Efficiency, EfficiencyFixtures, Repo}
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Efficiency.{Finding, Issue, IssueReview, Retention}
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

    for {key, value} <- settings, do: Settings.put(key, value, nil, "efficiency-issues-test")
    %{caller: Access.scope(user_fixture(%{role: "owner", people_read: true, content_read: true}))}
  end

  test "multiple results become evidence for one recommendation without destroying example decisions",
       %{caller: caller} do
    a = EfficiencyFixtures.seed()

    b =
      EfficiencyFixtures.seed(
        project: a.project,
        key: a.key,
        text: String.duplicate("Another necessary reference ", 800)
      )

    [first | _] = analyze(caller, a)

    {:ok, _} =
      Efficiency.review(caller, first, %{
        expected_revision: 0,
        status: "dismissed",
        rationale: "Necessary reference"
      })

    analyze(caller, b)
    assert {:ok, [issue]} = Efficiency.issues(caller, project_id: a.project.id)
    assert issue.metrics["example_count"] == 2
    assert issue.metrics["distinct_requests"] == 8
    assert issue.review_origin == "examples"
    # The recommendation steers toward cache-neutral source-side shortening.
    assert issue.recommendation_key == "review_tool_result_retention.v1"
    assert issue.recommendation =~ "shortening it at the source"
    assert issue.recommendation =~ "Avoid removing or compacting results already in history"
    assert issue.recommendation =~ "Compare task outcomes"
    assert {:ok, detail} = Efficiency.issue(caller, issue.id)
    assert {:ok, reviewed} = Efficiency.review_issue(caller, issue.id, attrs(detail, "dismissed"))
    assert reviewed.review_state == "dismissed"
    assert Repo.get!(Finding, first).review_state == "dismissed"
    assert Repo.aggregate(Issue, :count) == 1
    assert Repo.aggregate(IssueReview, :count) == 1

    assert {:error, :conflict} =
             Efficiency.review_issue(caller, issue.id, attrs(detail, "resolved"))
  end

  test "personal keys consolidate within one owner and never expose another owner or shared review",
       %{caller: caller} do
    shared = EfficiencyFixtures.seed()
    alice = member(shared.project.id)
    bob = member(shared.project.id)
    a = EfficiencyFixtures.seed(project: shared.project, caller: alice)
    a2 = EfficiencyFixtures.seed(project: shared.project, caller: alice)
    b = EfficiencyFixtures.seed(project: shared.project, caller: bob)
    Enum.each([shared, a, a2, b], &analyze(caller, &1))
    assert {:ok, all} = Efficiency.issues(caller, project_id: shared.project.id)
    assert length(all) == 3
    assert {:ok, [own]} = Efficiency.issues(alice, project_id: shared.project.id)
    assert own.metrics["example_count"] == 2
    assert own.scope_kind == "individual"
    assert {:ok, detail} = Efficiency.issue(alice, own.id)
    assert {:ok, _} = Efficiency.review_issue(alice, own.id, attrs(detail, "reviewed"))

    for hidden <- Enum.reject(all, &(&1.id == own.id)) do
      assert {:error, :not_found} = Efficiency.issue(alice, hidden.id)

      assert {:error, :forbidden} =
               Efficiency.review_issue(alice, hidden.id, attrs(detail, "resolved"))
    end
  end

  test "new evidence preserves resolution, rejects stale evidence, and never creates savings", %{
    caller: caller
  } do
    a = EfficiencyFixtures.seed()
    analyze(caller, a)
    {:ok, [issue]} = Efficiency.issues(caller)
    {:ok, detail} = Efficiency.issue(caller, issue.id)
    b = EfficiencyFixtures.seed(project: a.project, key: a.key)
    analyze(caller, b)

    assert {:error, :evidence_changed} =
             Efficiency.review_issue(caller, issue.id, attrs(detail, "resolved"))

    {:ok, current} = Efficiency.issue(caller, issue.id)
    assert {:ok, resolved} = Efficiency.review_issue(caller, issue.id, attrs(current, "resolved"))
    assert resolved.verification_state == "inconclusive"
    c = EfficiencyFixtures.seed(project: a.project, key: a.key)
    analyze(caller, c)
    {:ok, after_new} = Efficiency.issue(caller, issue.id)
    assert after_new.issue.review_state == "resolved"
    assert after_new.issue.evidence_changed
    assert after_new.issue.metrics["verified_savings_usd"] == nil
  end

  test "one forgotten supporting occurrence hides and scrubs a consolidated narrative", %{
    caller: caller
  } do
    a = EfficiencyFixtures.seed()
    analyze(caller, a)
    {:ok, [issue]} = Efficiency.issues(caller)
    {:ok, detail} = Efficiency.issue(caller, issue.id)
    {:ok, _} = Efficiency.review_issue(caller, issue.id, attrs(detail, "reviewed"))
    {:ok, before} = Efficiency.issue(caller, issue.id)
    assert hd(before.reviews).rationale == "Investigate context retention"
    id = hd(a.ids)

    Repo.delete_all(
      from c in "raw_captures", where: c.gateway_request_id == type(^id, :binary_id)
    )

    # An expired capture alone leaves the reviewer's note; forgotten content
    # withdraws it.
    {:ok, captured_gone} = Efficiency.issue(caller, issue.id)
    assert hd(captured_gone.reviews).rationale == "Investigate context retention"

    hashes =
      from b in "request_input_blocks",
        where: b.gateway_request_id == type(^id, :binary_id),
        select: b.block_hash

    Repo.update_all(from(c in "content_blocks", where: c.hash in subquery(hashes)),
      set: [content_forgotten_at: NaiveDateTime.utc_now()]
    )

    {:ok, after_expiry} = Efficiency.issue(caller, issue.id)
    assert hd(after_expiry.reviews).rationale == nil
    assert after_expiry.issue.review_state == "reviewed"
    assert Retention.sweep(DateTime.utc_now(), raise_on_error: true) >= 1
    assert Repo.one!(IssueReview).rationale == nil
  end

  test "inherited dismissals are not reopened by consolidation and reingest reruns", %{
    caller: caller
  } do
    a = EfficiencyFixtures.seed()
    ids = analyze(caller, a)

    for id <- ids,
        do:
          Efficiency.review(caller, id, %{
            expected_revision: 0,
            status: "dismissed",
            rationale: "Useful reference"
          })

    analyze(caller, a)
    {:ok, [issue]} = Efficiency.issues(caller)
    assert issue.review_state == "dismissed"
    assert issue.review_origin == "examples"
    assert Repo.aggregate(IssueReview, :count) == 0
  end

  test "parent prose expires at thirty days even when query policy permits a longer window", %{
    caller: caller
  } do
    table = SettingsCache.table()
    cached = :ets.lookup(table, "query.max_window_days")

    on_exit(fn ->
      :ets.delete(table, "query.max_window_days")
      Enum.each(cached, &:ets.insert(table, &1))
    end)

    {:ok, _} = Settings.put("query.max_window_days", 60, nil, "efficiency-issues-test")
    f = EfficiencyFixtures.seed()
    analyze(caller, f)
    {:ok, [issue]} = Efficiency.issues(caller)
    {:ok, detail} = Efficiency.issue(caller, issue.id)
    {:ok, _} = Efficiency.review_issue(caller, issue.id, attrs(detail, "reviewed"))
    old = DateTime.add(DateTime.utc_now(), -31, :day)
    id = hd(f.ids)

    Repo.update_all(from(r in Ixway.Observe.RequestRecord, where: r.id == ^id),
      set: [requested_at: old]
    )

    Repo.update_all(from(o in Efficiency.Occurrence, where: o.request_id == ^id),
      set: [requested_at: old]
    )

    {:ok, current} = Efficiency.issue(caller, issue.id)
    refute current.coverage.partial
    assert current.issue.metrics["distinct_requests"] == 3
    assert hd(current.reviews).rationale == nil
    assert Retention.sweep(DateTime.utc_now(), raise_on_error: true) >= 1
    assert Repo.one!(IssueReview).rationale == nil
  end

  defp analyze(caller, f) do
    {:ok, %{finding_ids: ids}} =
      Efficiency.analyze(caller, f.project.id, since: f.since, until: f.until)

    ids
  end

  defp attrs(detail, status),
    do: %{
      expected_revision: detail.issue.review_revision,
      evidence_revision: detail.review_evidence_revision,
      status: status,
      rationale: "Investigate context retention",
      remediation_ref: "experiment-1"
    }

  defp member(project) do
    user = user_fixture(%{role: "member", people_read: false, content_read: true})

    Repo.insert!(%AccessGrant{
      user_id: user.id,
      project_id: project,
      role: "member",
      people_read: false,
      content_read: true
    })

    Access.scope(user)
  end
end
