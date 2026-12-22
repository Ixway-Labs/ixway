defmodule Ixway.Org.AuditTest do
  @moduledoc """
  The org audit checks have to be able to flag (ADR-0015): each is shown
  clean on a seeded corpus and then red after one deliberate break.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Execution.Project
  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Spend}
  alias Ixway.Org
  alias Ixway.Org.Audit

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  test "conservation holds on settled traffic and flags a lost rollup bucket" do
    {:ok, key, _} = Keys.create_key(%{name: "org-audit-#{System.unique_integer([:positive])}"})
    now = DateTime.utc_now()

    settle!(requested_at: DateTime.add(now, -7200, :second), key: key, account_uuid: "acct-a")
    settle!(requested_at: DateTime.add(now, -30, :second), key: key)
    Observe.sync()

    since = DateTime.add(now, -3 * 3600, :second)
    assert Audit.conservation_findings(since) == []

    Repo.delete_all(from(s in "spend_rollups", where: s.dimension == "identity"))

    findings = Audit.conservation_findings(since)
    assert findings != []
    assert Enum.any?(findings, &(&1 =~ "org tree"))
  end

  test "activity agrees with the tree fold per scope, and flags a lost rollup bucket" do
    corpus = Ixway.WorkforceCorpus.seed()
    since = DateTime.add(corpus.now, -3, :hour)

    assert Audit.activity_findings(since) == []

    # The fold reads the rollup, the activity read reads raw rows: a lost
    # bucket makes the "Who" table and "What it was for" disagree.
    Repo.delete_all(from(s in "spend_rollups", where: s.dimension == "identity"))

    findings = Audit.activity_findings(since)
    assert findings != []
    assert Enum.any?(findings, &(&1 =~ "activity for"))
  end

  test "all-unpriced activity conserves nullable spend and distinguishes a lost priced zero" do
    {:ok, key, _} =
      Keys.create_key(%{name: "org-unpriced-audit-#{System.unique_integer([:positive])}"})

    now = DateTime.utc_now()
    settle!(requested_at: DateTime.add(now, -7200, :second), key: key)
    Observe.sync()
    since = DateTime.add(now, -10_800, :second)

    filter = %Ixway.Query.Filter{
      entity: :requests,
      time_range: %{window: nil, from: since, to: nil}
    }

    assert [%{requests: 1, cost_usd: nil}] = Org.activity(filter)
    assert Org.spend(since).total.cost_usd == nil
    assert Audit.activity_findings(since) == []

    # The ledger now contains a genuine priced zero that its rollup lost.
    # Zero and wholly unknown cost must remain distinct in the audit too.
    Repo.update_all(Ixway.Observe.RequestRecord, set: [cost_usd: Decimal.new(0), unpriced: false])
    assert [%{cost_usd: cost}] = Org.activity(filter)
    assert Decimal.equal?(cost, 0)
    assert Org.spend(since).total.cost_usd == nil
    assert Enum.any?(Audit.activity_findings(since), &(&1 =~ "$0" and &1 =~ "nothing priced"))
  end

  test "integrity is clean once keys are seeded, and flags an unbound key and a retired unit" do
    {:ok, key, _} = Keys.create_key(%{name: "org-unbound-#{System.unique_integer([:positive])}"})
    :ok = Org.ensure_key_principals()

    {findings, notes} = split(Audit.integrity_findings(nil))
    assert findings == []

    # Release the seed binding: the key now resolves to nobody.
    [binding] = Org.list_identities() |> Enum.filter(&(&1.value == key.id))
    {:ok, _} = Org.release_identity(binding.id)

    {findings, _notes} = split(Audit.integrity_findings(nil))
    assert Enum.any?(findings, &(&1 =~ key.name))

    # A current membership in a retired unit is a finding too.
    {:ok, unit} = Org.create_unit(%{name: "Sunset"})
    {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Left behind"})
    {:ok, _} = Org.create_membership(%{principal_id: person.id, org_unit_id: unit.id})
    {:ok, _} = Org.update_unit(unit.id, %{status: "retired"})

    {findings, _notes} = split(Audit.integrity_findings(nil))
    assert Enum.any?(findings, &(&1 =~ "retired unit /sunset"))

    assert Enum.any?(notes, &(&1 =~ "identity coverage")) or notes == []
  end

  test "the coverage note counts resolvable requests by dialect" do
    {:ok, key, _} = Keys.create_key(%{name: "org-cov-#{System.unique_integer([:positive])}"})
    :ok = Org.ensure_key_principals()
    now = DateTime.utc_now()

    {:ok, ann} = Org.create_principal(%{kind: "human", display_name: "Ann"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: ann.id, kind: "asserted_user", value: "user-ann"})

    settle!(requested_at: DateTime.add(now, -60, :second), key: key)
    settle!(requested_at: DateTime.add(now, -50, :second))
    # An OpenAI-dialect client naming a bound person resolves with no key.
    settle!(
      requested_at: DateTime.add(now, -40, :second),
      ingress_dialect: :openai_chat,
      asserted_user: "user-ann"
    )

    Observe.sync()

    {_findings, notes} = split(Audit.integrity_findings(DateTime.add(now, -120, :second)))
    assert [note] = notes
    assert note =~ "anthropic: 1/2 resolve to a principal"
    assert note =~ "openai_chat: 1/1 resolve to a principal"
  end

  test "identity integrity permits the same claim in separate projects and authenticated sources" do
    other = Repo.insert!(Project.changeset(%Project{}, %{slug: "audit-other", name: "Other"}))
    {:ok, first, _} = Keys.create_key(%{name: "audit-source-first"})
    {:ok, second, _} = Keys.create_key(%{name: "audit-source-second"})
    :ok = Org.ensure_key_principals()

    for {project_id, source_key_id, label} <- [
          {first.project_id, nil, "Project claim"},
          {first.project_id, first.id, "First source"},
          {first.project_id, second.id, "Second source"},
          {other.id, nil, "Other project"}
        ] do
      {:ok, principal} =
        Org.create_principal(%{project_id: project_id, kind: "human", display_name: label})

      {:ok, _} =
        Org.claim_identity(%{
          principal_id: principal.id,
          source_key_id: source_key_id,
          kind: "asserted_user",
          value: "same-assertion"
        })
    end

    {findings, _notes} = split(Audit.integrity_findings(nil))
    assert findings == []
  end

  test "coverage resolves each occurrence within its stored project" do
    other = Repo.insert!(Project.changeset(%Project{}, %{slug: "audit-coverage", name: "Other"}))
    {:ok, key, _} = Keys.create_key(%{name: "audit-project-key", project_id: other.id})
    :ok = Org.ensure_key_principals()
    now = DateTime.utc_now()

    settle!(requested_at: DateTime.add(now, -30, :second), key: key)
    Observe.sync()

    {findings, notes} = split(Audit.integrity_findings(DateTime.add(now, -60, :second)))
    assert findings == []
    assert [note] = notes
    assert note =~ "anthropic: 1/1 resolve to a principal"
  end

  test "a key claim in another project neither hides an unbound key nor skips its seed" do
    other = Repo.insert!(Project.changeset(%Project{}, %{slug: "audit-key-scope", name: "Other"}))
    {:ok, key, _} = Keys.create_key(%{name: "audit-scope-seed"})

    {:ok, foreign} =
      Org.create_principal(%{project_id: other.id, kind: "service", display_name: "Foreign"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: foreign.id, kind: "virtual_key", value: key.id})

    {findings, _notes} = split(Audit.integrity_findings(nil))
    assert Enum.any?(findings, &(&1 =~ "active key #{key.name} has no principal"))

    :ok = Org.ensure_key_principals()
    assert {:principal, first_id} = Org.resolve(%{key_id: key.id}, Org.mapping())
    refute first_id == foreign.id

    :ok = Org.ensure_key_principal(key)
    assert {:principal, ^first_id} = Org.resolve(%{key_id: key.id}, Org.mapping())
    {findings, _notes} = split(Audit.integrity_findings(nil))
    assert findings == []
  end

  test "global spend and activity conserve separate project/source namespaces and dated placements" do
    other =
      Repo.insert!(Project.changeset(%Project{}, %{slug: "global-reporting", name: "Other"}))

    {:ok, first, _} = Keys.create_key(%{name: "global-source"})
    {:ok, fallback, _} = Keys.create_key(%{name: "global-fallback"})
    {:ok, foreign, _} = Keys.create_key(%{name: "global-foreign", project_id: other.id})
    {:ok, old_unit} = Org.create_unit(%{name: "Engineering"})
    {:ok, new_unit} = Org.create_unit(%{name: "Moved"})
    {:ok, other_unit} = Org.create_unit(%{name: "Engineering", project_id: other.id})

    hour =
      DateTime.utc_now()
      |> DateTime.to_unix()
      |> div(3600)
      |> Kernel.*(3600)
      |> DateTime.from_unix!()

    since = DateTime.add(hour, -4, :hour)

    principals =
      for {key, source, unit, label} <- [
            {first, first.id, old_unit, "Source person"},
            {fallback, nil, old_unit, "Project person"},
            {foreign, nil, other_unit, "Foreign person"}
          ] do
        {:ok, person} =
          Org.create_principal(%{kind: "human", display_name: label, project_id: key.project_id})

        {:ok, _} =
          Org.claim_identity(%{
            principal_id: person.id,
            source_key_id: source,
            kind: "asserted_user",
            value: "same-client-value"
          })

        {:ok, _} =
          Org.create_membership(%{
            principal_id: person.id,
            org_unit_id: unit.id,
            valid_from: since
          })

        person
      end

    [source_person, project_person, foreign_person] = principals

    {:ok, _} =
      Org.create_membership(%{
        principal_id: source_person.id,
        org_unit_id: new_unit.id,
        valid_from: DateTime.add(hour, -1, :hour)
      })

    settle!(
      key: first,
      asserted_user: "same-client-value",
      requested_at: DateTime.add(hour, -7200 + 60)
    )

    settle!(
      key: first,
      asserted_user: "same-client-value",
      requested_at: DateTime.add(hour, -1800)
    )

    settle!(
      key: fallback,
      asserted_user: "same-client-value",
      requested_at: DateTime.add(hour, -1700)
    )

    settle!(
      key: foreign,
      asserted_user: "same-client-value",
      requested_at: DateTime.add(hour, -1600)
    )

    settle!(requested_at: DateTime.add(hour, -1500))
    Observe.sync()

    spend = Org.spend(since)
    assert spend.total.requests == 5
    assert spend.unattributed.totals.requests == 1

    counts =
      Enum.reduce(spend.principals, %{}, fn row, acc ->
        Map.update(acc, row.principal.id, row.totals.requests, &(&1 + row.totals.requests))
      end)

    assert counts == %{source_person.id => 2, project_person.id => 1, foreign_person.id => 1}

    assert Enum.any?(
             spend.principals,
             &(&1.principal.id == source_person.id and &1.unit.id == old_unit.id)
           )

    assert Enum.any?(
             spend.principals,
             &(&1.principal.id == source_person.id and &1.unit.id == new_unit.id)
           )

    assert Audit.conservation_findings(since) == []
    assert Audit.activity_findings(since) == []

    folded = Org.fold_slices(Spend.by_dimension(:identity, since), Org.global_mapping())
    assert folded.total.requests == 5
    assert Map.new(folded.principals, &{&1.principal.id, &1.totals.requests}) == counts
    beta = Spend.identity_value(other.id, foreign.id, nil, "same-client-value", nil)
    assert {:principal, foreign_person.id} == Org.resolve(beta, Org.global_mapping())
    assert :unattributed == Org.resolve(beta, Org.mapping())

    assert :unattributed ==
             Org.resolve(
               Spend.identity_value(foreign.id, nil, "same-client-value", nil),
               Org.global_mapping()
             )
  end

  defp split(results) do
    {notes, findings} = Enum.split_with(results, &match?({:note, _}, &1))
    {findings, Enum.map(notes, fn {:note, text} -> text end)}
  end

  defp settle!(attrs) do
    {session_attrs, attrs} = Keyword.split(attrs, [:account_uuid, :device_id, :asserted_user])

    base = %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: "org-audit-model",
      resolved_model: "org-audit-model",
      usage_override: %{"input_tokens" => 10, "output_tokens" => 2},
      session:
        Map.merge(
          %{
            id: "org-audit-#{System.unique_integer([:positive])}",
            agent_id: nil,
            parent: nil,
            source: "client_header"
          },
          Map.new(session_attrs)
        ),
      request_body: ~s({"model":"org-audit-model","messages":[]}),
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end
end
