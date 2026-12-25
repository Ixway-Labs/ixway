defmodule Ixway.Efficiency.PromptDeliveryTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Efficiency, EfficiencyFixtures, Repo}
  alias Ixway.Accounts.{AccessAudit, AccessGrant}
  alias Ixway.Efficiency.{IssueReview, Occurrence}
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    settings = [
      {"query.enabled", true},
      {"query.prose_visible", false},
      {"insights.individual_level", true},
      {"insights.min_group_size", 1},
      {"insights.individual_narratives", false}
    ]

    table = SettingsCache.table()
    cached = Map.new(settings, fn {key, _} -> {key, :ets.lookup(table, key)} end)

    on_exit(fn ->
      for {key, rows} <- cached do
        :ets.delete(table, key)
        Enum.each(rows, &:ets.insert(table, &1))
      end
    end)

    for {key, value} <- settings, do: Settings.put(key, value, nil, "prompt-test")
    %{owner: Access.scope(user_fixture())}
  end

  test "all library templates need authentication but no project export or content grant" do
    caller = Access.scope(user_fixture(%{role: "member", export_aggregate: false}))
    {:ok, definitions} = Efficiency.library(caller)

    for definition <- definitions do
      assert {:ok, prompt} = Efficiency.improvement_prompt(caller, :type, definition["type_id"])
      assert prompt.context_kind == :type
      assert prompt.type_version == definition["type_version"]
    end

    assert {:error, :forbidden} =
             Efficiency.improvement_prompt(nil, :type, "ixway.tool_result_replay")

    assert {:error, :not_found} = Efficiency.improvement_prompt(caller, :type, "unknown")
    assert {:error, :invalid_target} = Efficiency.improvement_prompt(caller, :unknown, "id")
  end

  test "authorized summaries work without content disclosure and never export source prose",
       ctx do
    f = EfficiencyFixtures.seed(text: String.duplicate("PRIVATE_TOOL_CONTENT ", 1_000))
    finding = analyze(ctx.owner, f)
    jobs = Repo.aggregate(Oban.Job, :count)

    Access.audit(ctx.owner, :export_aggregate, Ecto.UUID.generate(), :allowed, %{
      reason: "unrelated_fixture_export"
    })

    for {kind, id} <- [issue: finding.issue_id, finding: finding.id] do
      assert {:ok, prompt} = Efficiency.improvement_prompt(ctx.owner, kind, id)
      assert prompt.context_kind == kind
      refute prompt.text =~ "PRIVATE_TOOL_CONTENT"
      refute prompt.text =~ f.key.id
      refute prompt.text =~ f.project.id
    end

    assert Repo.aggregate(from(r in IssueReview, where: r.issue_id == ^finding.issue_id), :count) ==
             0

    assert Repo.aggregate(Oban.Job, :count) == jobs

    assert Repo.aggregate(
             from(a in AccessAudit,
               where:
                 a.action == "export_aggregate" and a.outcome == "allowed" and
                   a.resource_id in ^[finding.issue_id, finding.id]
             ),
             :count
           ) == 2
  end

  test "a person's own filled-in prompt needs no export grant and has its own audit action",
       ctx do
    project = EfficiencyFixtures.seed().project
    user = user_fixture(%{role: "member", people_read: false, content_read: false})
    Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})
    caller = Access.scope(user)
    f = EfficiencyFixtures.seed(project: project, caller: caller)
    finding = analyze(ctx.owner, f)

    for {kind, id} <- [issue: finding.issue_id, finding: finding.id] do
      assert {:ok, prompt} = Efficiency.improvement_prompt(caller, kind, id)
      assert prompt.context_kind == kind
    end

    assert [%{outcome: "allowed"}, %{outcome: "allowed"}] = audits(user, "efficiency_self_export")
    assert audits(user, "export_aggregate") == []
  end

  test "reading somebody else's finding still does not allow exporting it", ctx do
    project = EfficiencyFixtures.seed().project
    colleague = user_fixture(%{role: "member"})
    Repo.insert!(%AccessGrant{user_id: colleague.id, project_id: project.id, role: "member"})
    f = EfficiencyFixtures.seed(project: project, caller: Access.scope(colleague))
    finding = analyze(ctx.owner, f)

    # An organization owner without the bit reads everything, their own included.
    reader =
      Access.scope(user_fixture(%{role: "owner", people_read: true, export_aggregate: false}))

    own = EfficiencyFixtures.seed(project: project, caller: reader)
    own_finding = analyze(ctx.owner, own)
    assert {:ok, _} = Efficiency.issue(reader, finding.issue_id)

    for {kind, id} <- [issue: finding.issue_id, finding: finding.id] do
      assert {:error, :forbidden} = Efficiency.improvement_prompt(reader, kind, id)
    end

    assert [%{outcome: "denied"}, %{outcome: "denied"}] = audits(reader.user, "export_aggregate")
    assert {:ok, _} = Efficiency.improvement_prompt(reader, :issue, own_finding.issue_id)
    assert {:ok, _} = Efficiency.improvement_prompt(reader, :finding, own_finding.id)
  end

  defp audits(user, action) do
    Repo.all(from a in AccessAudit, where: a.actor_id == ^user.id and a.action == ^action)
  end

  test "export permission cannot grant cross-project access and stale callers lose access", ctx do
    f = EfficiencyFixtures.seed()
    finding = analyze(ctx.owner, f)
    user = user_fixture(%{role: "member", people_read: true, export_aggregate: true})
    caller = Access.scope(user)

    for {kind, id} <- [issue: finding.issue_id, finding: finding.id] do
      assert {:error, :not_found} = Efficiency.improvement_prompt(caller, kind, id)
    end

    grant =
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: f.project.id,
        role: "analyst",
        people_read: true,
        export_aggregate: true
      })

    assert {:ok, _} = Efficiency.improvement_prompt(caller, :issue, finding.issue_id)
    Repo.delete!(grant)
    assert {:error, :not_found} = Efficiency.improvement_prompt(caller, :issue, finding.issue_id)
  end

  test "withdrawn occurrences and disabled policy cannot produce a populated prompt", ctx do
    f = EfficiencyFixtures.seed()
    finding = analyze(ctx.owner, f)
    assert {:ok, _} = Efficiency.improvement_prompt(ctx.owner, :finding, finding.id)
    Settings.put("query.enabled", false)
    assert {:error, _} = Efficiency.improvement_prompt(ctx.owner, :issue, finding.issue_id)
    assert {:ok, _} = Efficiency.improvement_prompt(ctx.owner, :type, finding.type_id)
    Settings.put("query.enabled", true)
    Repo.delete_all(from o in Occurrence, where: o.finding_id == ^finding.id)
    assert {:error, :not_found} = Efficiency.improvement_prompt(ctx.owner, :finding, finding.id)

    assert {:error, :not_found} =
             Efficiency.improvement_prompt(ctx.owner, :issue, finding.issue_id)
  end

  test "a finding's prompt cites the catalog type version it was established under", ctx do
    f = EfficiencyFixtures.seed()
    finding = analyze(ctx.owner, f)
    assert finding.type_version == "0.2.0"

    assert {:ok, current} = Efficiency.improvement_prompt(ctx.owner, :finding, finding.id)
    assert current.type_version == "0.2.0"
    assert current.text =~ "Shorten the result at the source"
    refute current.text =~ "review bounded history/context assembly"

    Repo.update_all(from(r in Ixway.Efficiency.Finding, where: r.id == ^finding.id),
      set: [type_version: "0.1.0"]
    )

    assert {:ok, earlier} = Efficiency.improvement_prompt(ctx.owner, :finding, finding.id)
    assert earlier.type_version == "0.1.0"
    assert earlier.text =~ "review bounded history/context assembly"

    Repo.update_all(from(r in Ixway.Efficiency.Finding, where: r.id == ^finding.id),
      set: [type_version: "9.9.9"]
    )

    assert {:error, :not_found} = Efficiency.improvement_prompt(ctx.owner, :finding, finding.id)
  end

  defp analyze(caller, f) do
    {:ok, _} = Efficiency.analyze(caller, f.project.id, since: f.since, until: f.until)
    {:ok, findings} = Efficiency.list(caller, project_id: f.project.id)
    ids = Enum.map(findings, & &1.id)

    id =
      Repo.one!(
        from row in Ixway.Efficiency.Finding,
          where: row.id in ^ids and row.virtual_key_id == ^f.key.id,
          select: row.id
      )

    Enum.find(findings, &(&1.id == id))
  end
end
