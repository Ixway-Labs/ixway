defmodule Ixway.Efficiency.SecurityTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Efficiency, EfficiencyFixtures, Repo}
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Efficiency.{Finding, Replay, Review, Run, Worker}
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{ContentBlock, ToolCall}
  alias Ixway.Observe.Extract.{CallInsight, LabeledCall}
  alias Ixway.Operator.{Settings, SettingsCache}

  defmodule ExpiringSource do
    @behaviour Ixway.Efficiency.Detector

    @impl true
    def candidates(snapshot, config) do
      candidates = Replay.candidates(snapshot, config)
      Repo.delete_all("block_sequences")
      candidates
    end
  end

  defmodule RevokingSource do
    @behaviour Ixway.Efficiency.Detector

    @impl true
    def candidates(snapshot, config) do
      candidates = Replay.candidates(snapshot, config)
      Repo.delete_all(AccessGrant)
      candidates
    end
  end

  defmodule ReclassifyingSource do
    @behaviour Ixway.Efficiency.Detector

    @impl true
    def candidates(snapshot, config) do
      candidates = Replay.candidates(snapshot, config)
      Repo.update_all("gateway_requests", set: [request_class: "utility"])
      candidates
    end
  end

  setup do
    keys =
      ~w(query.enabled query.prose_visible insights.individual_level insights.min_group_size insights.individual_narratives)

    table = SettingsCache.table()
    cached = Map.new(keys, &{&1, :ets.lookup(table, &1)})

    # DataCase rolls database writes back after on_exit. Only the node-local
    # projection needs restoring here; an unboxed database restore would wait
    # on the still-open sandbox transaction's settings-row locks.
    on_exit(fn ->
      for {key, rows} <- cached do
        :ets.delete(table, key)
        Enum.each(rows, &:ets.insert(table, &1))
      end
    end)

    source = "efficiency-security-#{Ecto.UUID.generate()}"

    for {key, value} <- [
          {"query.enabled", true},
          {"query.prose_visible", true},
          {"insights.individual_level", true},
          {"insights.min_group_size", 1},
          {"insights.individual_narratives", true}
        ] do
      {:ok, _} = Settings.put(key, value, nil, source)
    end

    owner = user_fixture(%{role: "owner", people_read: true, content_read: true})
    %{owner: Access.scope(owner)}
  end

  test "personal custody isolates same-project findings, evidence and review", %{owner: owner} do
    first = EfficiencyFixtures.seed()
    alice = member(first.project.id)
    bob = member(first.project.id)
    a = EfficiencyFixtures.seed(project: first.project, caller: alice.scope)
    b = EfficiencyFixtures.seed(project: first.project, caller: bob.scope)
    aid = analyze(owner, a)
    bid = analyze(owner, b)

    assert {:ok, rows} = Efficiency.list(alice.scope)
    assert Enum.map(rows, & &1.id) == [aid]
    assert {:ok, own_detail} = Efficiency.get(alice.scope, aid)
    # A privileged run can cover every key in this project. Its denominator
    # must not disclose Bob's or the system key's traffic to Alice.
    for assessment <- own_detail.assessments do
      assert assessment.coverage["eligible_requests_selected"] in [nil, 4]
      assert assessment.coverage["matched_paired_positions"] in [nil, 4]
    end

    assert {:error, _} = Efficiency.get(alice.scope, bid)
    assert {:ok, hidden} = Efficiency.get(owner, bid)
    assert {:error, _} = Efficiency.evidence(alice.scope, aid, hd(hidden.occurrences).id)
    assert {:error, _} = Efficiency.review(alice.scope, bid, review_attrs(0))
    assert {:error, _} = Efficiency.analyze(alice.scope, Ecto.UUID.generate())

    Repo.delete!(alice.grant)
    assert {:error, _} = Efficiency.get(alice.scope, aid)
    assert {:error, _} = Efficiency.review(alice.scope, aid, review_attrs(0))
    assert {:error, _} = Efficiency.analyze(alice.scope, a.project.id)
  end

  test "shared custody remains visible to an aggregate reader without personal ownership", %{
    owner: owner
  } do
    system = EfficiencyFixtures.seed()
    project_id = system.project.id
    {:ok, app} = Keys.create_application(owner, project_id, %{name: "Efficiency service"})

    {:ok, key, _token} =
      Keys.create_key(owner, %{
        name: "Efficiency service",
        project_id: project_id,
        custody_kind: "service",
        application_id: app.id,
        service_custodian_user_id: owner.actor_id
      })

    service = EfficiencyFixtures.seed(project: system.project, key: key)
    operator = Access.deployment_operator()

    for fixture <- [system, service] do
      id = analyze(owner, fixture)
      assert {:ok, %{owned_by_caller: false, can_review: false}} = Efficiency.get(operator, id)
      assert {:error, :not_found} = Efficiency.get(nil, id)
    end

    assert {:ok, [_issue]} = Efficiency.issues(operator, project_id: project_id)
    assert {:ok, []} = Efficiency.issues(operator, project_id: project_id, own_only: true)
    assert {:ok, []} = Efficiency.issues(nil, project_id: project_id, own_only: true)
  end

  test "metadata-only delivery strips review content and digest identities", %{owner: owner} do
    f = EfficiencyFixtures.seed()
    id = analyze(owner, f)
    reader = member(f.project.id, "analyst", true)

    assert {:ok, _} =
             Efficiency.review(owner, id, %{
               expected_revision: 0,
               status: "dismissed",
               rationale: "Private review narrative",
               remediation_ref: "private/path/change"
             })

    assert {:ok, detail} = Efficiency.get(reader.scope, id)
    refute detail.content_visible
    assert [%{rationale: nil, remediation_ref: nil}] = detail.reviews
    assert detail.labels == []
    assert detail.tools == []
    assert detail.content_state == "restricted"
    refute Enum.any?(detail.occurrences, & &1.content_available)
    assert {:error, _} = Efficiency.evidence(reader.scope, id, hd(detail.occurrences).id)
    rendered = inspect(detail)
    refute rendered =~ "Private review narrative"
    refute rendered =~ "private/path/change"
    refute rendered =~ "block_hash"
    refute rendered =~ "result_hash"
    refute rendered =~ "digest_hash"
  end

  test "removing one occurrence capture denies its content despite another retained copy", %{
    owner: owner
  } do
    f = EfficiencyFixtures.seed(text: String.duplicate("秘密資料", 3000))
    id = analyze(owner, f)
    assert {:ok, detail} = Efficiency.get(owner, id)
    [first, second | _] = detail.occurrences
    assert {:ok, excerpt} = Efficiency.evidence(owner, id, first.id)
    assert String.valid?(excerpt.text)
    assert byte_size(excerpt.text) <= 8192
    assert excerpt.truncated

    Repo.delete_all(
      from c in "raw_captures", where: c.gateway_request_id == type(^first.request_id, :binary_id)
    )

    assert {:error, _} = Efficiency.evidence(owner, id, first.id)
    assert {:ok, _} = Efficiency.evidence(owner, id, second.id)
    assert {:ok, refreshed} = Efficiency.get(owner, id)
    [unavailable, available | _] = refreshed.occurrences
    refute unavailable.content_available
    assert available.content_available
    assert refreshed.content_state == "available"
    assert refreshed.finding.metrics["result_bytes"] == second.stored_bytes
  end

  test "forgotten content hides persisted narratives without resolving the finding", %{
    owner: owner
  } do
    f = EfficiencyFixtures.seed()
    id = analyze(owner, f)

    assert {:ok, _} =
             Efficiency.review(owner, id, %{
               expected_revision: 0,
               status: "dismissed",
               rationale: "Necessary private reference",
               remediation_ref: "private/remediation"
             })

    assert {:ok, before} = Efficiency.get(owner, id)
    assert before.content_visible

    Repo.update_all(ContentBlock,
      set: [content: nil, content_omitted: true, content_forgotten_at: DateTime.utc_now()]
    )

    assert {:ok, after_forgetting} = Efficiency.get(owner, id)
    refute after_forgetting.content_visible
    assert after_forgetting.content_state == "unavailable"
    assert after_forgetting.tools == []
    refute Enum.any?(after_forgetting.occurrences, & &1.content_available)
    assert after_forgetting.finding.review_state == "dismissed"
    assert [%{rationale: nil, remediation_ref: nil}] = after_forgetting.reviews
    assert {:error, _} = Efficiency.evidence(owner, id, hd(before.occurrences).id)
  end

  test "with capture off, labels and review notes stay while the evidence is open and go once it is forgotten",
       %{owner: owner} do
    f = EfficiencyFixtures.seed(capture: false)
    id = analyze(owner, f)
    refute Repo.exists?(from c in ContentBlock, where: not is_nil(c.content))

    insight =
      Repo.insert!(%CallInsight{
        digest_hash: :crypto.strong_rand_bytes(32),
        summary: "Read the reference file",
        model_id: "test",
        backend_id: "test",
        taxonomy_version: "ixway.taxonomy.v2"
      })

    Repo.insert!(%LabeledCall{tool_call_id: Repo.one!(ToolCall).id, call_insight_id: insight.id})

    assert {:ok, _} =
             Efficiency.review(owner, id, %{
               expected_revision: 0,
               status: "dismissed",
               rationale: "Needed on every turn",
               remediation_ref: "PR 12"
             })

    assert {:ok, detail} = Efficiency.get(owner, id)
    refute detail.content_visible
    assert detail.content_state == "unavailable"
    assert detail.tools == ["read"]
    assert [%{summary: "Read the reference file"}] = detail.labels
    assert [%{rationale: "Needed on every turn", remediation_ref: "PR 12"}] = detail.reviews
    assert {:error, _} = Efficiency.evidence(owner, id, hd(detail.occurrences).id)

    Efficiency.Retention.sweep(DateTime.utc_now(), raise_on_error: true)
    assert Repo.one!(Review).rationale == "Needed on every turn"

    Repo.update_all(ContentBlock, set: [content_forgotten_at: DateTime.utc_now()])

    assert {:ok, forgotten} = Efficiency.get(owner, id)
    assert forgotten.labels == []
    assert forgotten.tools == []
    assert [%{rationale: nil, remediation_ref: nil}] = forgotten.reviews

    Efficiency.Retention.sweep(DateTime.utc_now(), raise_on_error: true)
    assert %{rationale: nil, remediation_ref: nil} = Repo.one!(Review)
  end

  test "a label attached through an unauthorized use block cannot explain visible results", %{
    owner: owner
  } do
    f = EfficiencyFixtures.seed()
    id = analyze(owner, f)
    call = Repo.one!(ToolCall)

    insight =
      Repo.insert!(%CallInsight{
        digest_hash: :crypto.strong_rand_bytes(32),
        summary: "Hidden original task",
        model_id: "test",
        backend_id: "test",
        taxonomy_version: "ixway.taxonomy.v2"
      })

    Repo.insert!(%LabeledCall{tool_call_id: call.id, call_insight_id: insight.id})
    assert {:ok, visible} = Efficiency.get(owner, id)
    assert Enum.any?(visible.labels, &(&1.summary == "Hidden original task"))
    assert visible.tools == ["read"]

    # A memoized/derived attachment alone is not authority over the call's
    # source. Its use half no longer occurs in any authorized carrier input.
    Repo.update!(Ecto.Changeset.change(call, use_block_hash: :crypto.strong_rand_bytes(32)))
    assert {:ok, hidden} = Efficiency.get(owner, id)
    assert hidden.labels == []
    assert hidden.tools == []
  end

  test "disabled narratives explain unavailable prose without disclosing attached tools", %{
    owner: owner
  } do
    f = EfficiencyFixtures.seed(tool: "private_reader")
    id = analyze(owner, f)
    {:ok, _} = Settings.put("insights.individual_narratives", false)
    assert {:ok, detail} = Efficiency.get(owner, id)
    assert detail.content_state == "restricted"
    assert detail.content_restriction == "individual_narratives_disabled"
    assert detail.tools == []
    refute Enum.any?(detail.occurrences, & &1.content_available)
  end

  test "comparison choices include only retained later findings on the same project and key", %{
    owner: owner
  } do
    first = EfficiencyFixtures.seed(since: DateTime.add(DateTime.utc_now(), -600))
    first_id = analyze(owner, first)

    later =
      EfficiencyFixtures.seed(
        project: first.project,
        key: first.key,
        since: DateTime.add(first.since, 300),
        text: String.duplicate("Later reference. ", 1200)
      )

    later_id = analyze(owner, later)

    other_key = EfficiencyFixtures.seed(project: first.project, since: later.since)
    analyze(owner, other_key)
    other_project = EfficiencyFixtures.seed(since: later.since)
    analyze(owner, other_project)

    overlapping =
      EfficiencyFixtures.seed(
        project: first.project,
        key: first.key,
        since: first.since,
        text: String.duplicate("Overlapping reference. ", 1000)
      )

    assert {:ok, _} =
             Efficiency.analyze(owner, overlapping.project.id,
               since: overlapping.since,
               until: overlapping.until
             )

    assert {:ok, detail} = Efficiency.get(owner, first_id)
    assert [%{id: ^later_id}] = detail.comparison_options
    refute inspect(detail.comparison_options) =~ "virtual_key_id"

    Repo.delete_all(from o in Ixway.Efficiency.Occurrence, where: o.finding_id == ^later_id)
    assert {:ok, refreshed} = Efficiency.get(owner, first_id)
    assert refreshed.comparison_options == []
  end

  test "competing reviews holding the same revision preserve one decision and one history row", %{
    owner: owner
  } do
    f = EfficiencyFixtures.seed()
    id = analyze(owner, f)

    # Both clients hold the same revision before either submits. The shared
    # SQL sandbox has one connection, so dispatch its transactions in order
    # rather than test pool checkout contention. The second client must not
    # overwrite the winner even though its previously loaded revision was valid.
    clients =
      ["dismissed", "resolved"]
      |> Enum.map(fn status ->
        Task.async(fn ->
          receive do
            :submit ->
              Efficiency.review(owner, id, %{
                expected_revision: 0,
                status: status,
                rationale: "Independent review"
              })
          end
        end)
      end)

    results =
      Enum.map(clients, fn client ->
        send(client.pid, :submit)
        Task.await(client, 15_000)
      end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :conflict})) == 1
    assert Repo.aggregate(from(r in Review, where: r.finding_id == ^id), :count) == 1
    assert {:ok, detail} = Efficiency.get(owner, id)
    assert detail.finding.review_revision == 1
    assert detail.finding.metrics["verified_savings_usd"] == nil
  end

  test "a queued scan runs as detection and the person who asked still sees only their own" do
    f = EfficiencyFixtures.seed()
    alice = member(f.project.id)
    lead = member(f.project.id, "project_admin")
    EfficiencyFixtures.seed(project: f.project, caller: alice.scope)
    own = EfficiencyFixtures.seed(project: f.project, caller: lead.scope)

    assert {:error, :forbidden} = Efficiency.enqueue(alice.scope, f.project.id)
    assert {:ok, first} = Efficiency.enqueue(lead.scope, f.project.id)
    assert {:ok, second} = Efficiency.enqueue(lead.scope, f.project.id)
    assert first.id != second.id
    assert :ok = Worker.perform(first)
    assert Repo.aggregate(Finding, :count) == 3
    assert Repo.one!(Run).actor_id == lead.scope.actor_id

    assert {:ok, [%{id: id}]} = Efficiency.list(lead.scope)
    assert Repo.get!(Finding, id).virtual_key_id == own.key.id
    # The same rule holds for the identifiers an immediate analysis returns.
    assert {:ok, %{finding_ids: [^id]}} = Efficiency.analyze(lead.scope, f.project.id)
  end

  test "evidence removed after selection cannot be imported as a fresh finding", %{owner: owner} do
    f = EfficiencyFixtures.seed()
    source(ExpiringSource)

    assert {:error, :stale_evidence} =
             Efficiency.analyze(owner, f.project.id,
               since: f.since,
               until: f.until,
               source: "security.fixture"
             )

    assert Repo.aggregate(Run, :count) == 0
    assert Repo.aggregate(Finding, :count) == 0
  end

  test "revocation between source execution and import leaves no analysis records" do
    project_fixture = EfficiencyFixtures.seed()
    member = member(project_fixture.project.id, "project_admin")
    f = EfficiencyFixtures.seed(project: project_fixture.project, caller: member.scope)
    source(RevokingSource)

    assert {:error, :forbidden} =
             Efficiency.analyze(member.scope, f.project.id,
               since: f.since,
               until: f.until,
               source: "security.fixture"
             )

    assert Repo.aggregate(Run, :count) == 0
    assert Repo.aggregate(Finding, :count) == 0
  end

  test "changed detector eligibility invalidates selection even while all bytes remain", %{
    owner: owner
  } do
    f = EfficiencyFixtures.seed()
    source(ReclassifyingSource)

    assert {:error, :stale_evidence} =
             Efficiency.analyze(owner, f.project.id,
               since: f.since,
               until: f.until,
               source: "security.fixture"
             )

    assert Repo.aggregate(Run, :count) == 0
    assert Repo.aggregate(Finding, :count) == 0
  end

  defp source(module) do
    original = Application.get_env(:ixway, Efficiency)
    Application.put_env(:ixway, Efficiency, sources: %{"security.fixture" => module})

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Efficiency, original),
        else: Application.delete_env(:ixway, Efficiency)
    end)
  end

  defp member(project_id, role \\ "member", people \\ false) do
    user = user_fixture(%{role: "member", people_read: false, content_read: false})

    grant =
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: project_id,
        role: role,
        people_read: people,
        content_read: false
      })

    %{scope: Access.scope(user), grant: grant}
  end

  defp analyze(owner, f) do
    assert {:ok, %{finding_ids: ids}} =
             Efficiency.analyze(owner, f.project.id, since: f.since, until: f.until)

    Repo.one!(
      from row in Finding,
        where: row.id in ^ids and row.virtual_key_id == ^f.key.id,
        select: row.id
    )
  end

  defp review_attrs(revision),
    do: %{expected_revision: revision, status: "reviewed", rationale: "Review request"}
end
