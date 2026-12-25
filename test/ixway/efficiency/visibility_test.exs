defmodule Ixway.Efficiency.VisibilityTest do
  @moduledoc """
  Who sees which finding, for every kind of reader, under every display setting
  and on every read surface (ADR-0304). One project holds a finding on each of
  Alice's key, Bob's key and a system key, all written by detection.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Automation, Efficiency, EfficiencyFixtures, Repo}
  alias Ixway.Accounts.{AccessGrant, UnitGrant}
  alias Ixway.Efficiency.{Dispatch, Finding, Scan, Scans}
  alias Ixway.Operator.{Settings, SettingsCache}

  @defaults %{
    "query.enabled" => true,
    "query.prose_visible" => true,
    "insights.individual_level" => true,
    "insights.min_group_size" => 1,
    "insights.individual_narratives" => true,
    "efficiency.detection" => "all"
  }

  @open %{}
  @floor %{"insights.min_group_size" => 10}
  @no_people %{"insights.individual_level" => false}
  @no_query %{"query.enabled" => false}
  @off %{"efficiency.detection" => "off"}

  # reader => posture => the owners whose findings they may see.
  @matrix [
    {:alice, [:alice], [:alice], [:alice]},
    {:bob, [:bob], [:bob], [:bob]},
    {:outsider, [], [], []},
    {:analyst, [], [], []},
    {:analyst_people, [:alice, :bob, :system], [], []},
    {:project_admin, [], [], []},
    {:project_admin_people, [:alice, :bob, :system], [], []},
    {:unit_leader, [], [], []},
    {:org_leader, [:system], [:system], [:system]},
    {:org_leader_people, [:alice, :bob, :system], [:system], [:system]},
    {:owner, [:alice, :bob, :system], [:system], [:system]},
    {:deployment, [:alice, :bob, :system], [:system], [:system]},
    {:nobody, [], [], []}
  ]

  setup do
    table = SettingsCache.table()
    cached = Map.new(@defaults, fn {key, _} -> {key, :ets.lookup(table, key)} end)

    on_exit(fn ->
      for {key, rows} <- cached do
        :ets.delete(table, key)
        Enum.each(rows, &:ets.insert(table, &1))
      end
    end)

    posture(@open)
    owner = Access.scope(user_fixture(%{role: "owner", people_read: true, content_read: true}))
    system = EfficiencyFixtures.seed()
    project = system.project
    alice = granted(project, "member")
    bob = granted(project, "member")
    a = EfficiencyFixtures.seed(project: project, caller: alice)
    b = EfficiencyFixtures.seed(project: project, caller: bob)

    detect()

    findings =
      Map.new([alice: a, bob: b, system: system], fn {name, f} ->
        {name, Repo.get_by!(Finding, virtual_key_id: f.key.id)}
      end)

    readers = %{
      alice: alice,
      bob: bob,
      outsider: Access.scope(user_fixture(%{role: "member"})),
      analyst: granted(project, "analyst"),
      analyst_people: granted(project, "analyst", people_read: true),
      project_admin: granted(project, "project_admin"),
      project_admin_people: granted(project, "project_admin", people_read: true),
      unit_leader: unit_leader(),
      org_leader: Access.scope(user_fixture(%{role: "leader", people_read: false})),
      org_leader_people: Access.scope(user_fixture(%{role: "leader", people_read: true})),
      owner: owner,
      deployment: Access.deployment_operator(),
      nobody: nil
    }

    %{project: project, findings: findings, readers: readers}
  end

  for {name, posture, column} <- [
        {"open settings", @open, 1},
        {"a group floor", @floor, 2},
        {"individual people off", @no_people, 3}
      ] do
    @posture posture
    @column column
    test "with #{name} each reader sees exactly their custody on every surface", ctx do
      posture(@posture)

      for row <- @matrix,
          do: assert_surfaces(ctx, elem(row, 0), Enum.sort(elem(row, @column)), @posture)
    end
  end

  test "the query plane and the detection switch hide everything from everyone", ctx do
    for posture <- [@no_query, @off], {name, _, _, _} <- @matrix do
      posture(posture)
      assert_surfaces(ctx, name, [], posture)
    end
  end

  test "privacy mode hides findings stored before it was turned on", ctx do
    key_id = ctx.findings.alice.virtual_key_id

    Repo.update_all(from(k in "virtual_keys", where: k.id == type(^key_id, :binary_id)),
      set: [privacy_mode: true]
    )

    assert_surfaces(ctx, :alice, [], :private_key)
    assert_surfaces(ctx, :owner, [:bob, :system], :private_key)
  end

  test "a service identity is limited by its own grants and owns nothing", ctx do
    {:ok, _identity, token} =
      Automation.create(ctx.readers.owner, %{
        name: "findings reader",
        actions: ["aggregate_read", "query_read"],
        project_ids: [ctx.project.id],
        global: false,
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    service = Automation.authenticate(token)
    assert service.actor_type == :service
    assert {:ok, []} = Efficiency.list(service, project_id: ctx.project.id)
    assert {:ok, []} = Efficiency.issues(service, project_id: ctx.project.id)
  end

  defp assert_surfaces(ctx, name, expected, posture) do
    reader = ctx.readers[name]
    at = "#{name} under #{inspect(posture)}"
    owners = Map.new(ctx.findings, fn {owner, f} -> {f.id, owner} end)
    issue_owners = Map.new(ctx.findings, fn {owner, f} -> {f.issue_id, owner} end)
    opts = [project_id: ctx.project.id]

    assert listed(Efficiency.list(reader, opts), owners) == expected, "list: #{at}"
    assert listed(Efficiency.issues(reader, opts), issue_owners) == expected, "issues: #{at}"

    {:ok, page} = Efficiency.findings_page(reader, opts)
    assert listed({:ok, page.issues}, issue_owners) == expected, "page: #{at}"
    assert listed({:ok, page.overview.examples}, owners) == expected, "overview: #{at}"
    assert page.overview.totals.findings == length(expected), "totals: #{at}"

    people = for {_id, _name} = person <- Efficiency.people(reader, opts), do: person
    expected_people = if :alice in expected and :bob in expected, do: 2, else: 0
    assert length(people) <= expected_people, "people: #{at}"

    for {owner, finding} <- ctx.findings do
      visible = owner in expected
      where = "#{owner}'s finding read by #{at}"
      assert match?({:ok, _}, Efficiency.get(reader, finding.id)) == visible, "get: #{where}"

      assert match?({:ok, _}, Efficiency.issue(reader, finding.issue_id)) == visible,
             "issue: #{where}"

      unless visible do
        occurrence =
          Repo.one!(
            from o in Ixway.Efficiency.Occurrence,
              where: o.finding_id == ^finding.id,
              limit: 1,
              select: o.id
          )

        review = %{expected_revision: 0, status: "reviewed", rationale: "No"}
        assert {:error, _} = Efficiency.evidence(reader, finding.id, occurrence)
        assert {:error, _} = Efficiency.improvement_prompt(reader, :finding, finding.id)
        assert {:error, _} = Efficiency.improvement_prompt(reader, :issue, finding.issue_id)
        assert {:error, _} = Efficiency.review(reader, finding.id, review)
        assert {:error, _} = Efficiency.review_issue(reader, finding.issue_id, review)
      end
    end
  end

  defp listed({:ok, rows}, owners), do: rows |> Enum.map(&owners[&1.id]) |> Enum.sort()

  defp posture(changes) do
    for {key, value} <- Map.merge(@defaults, changes),
        do: {:ok, _} = Settings.put(key, value, nil, "visibility-test")
  end

  defp detect do
    Dispatch.run("incremental")
    for scan <- Repo.all(Scan), do: assert(:ok = Scans.perform(scan.id, scan.revision))
    assert Repo.aggregate(Finding, :count) == 3
  end

  defp granted(project, role, attrs \\ []) do
    user = user_fixture(%{role: "member", people_read: false, content_read: false})

    Repo.insert!(
      struct(%AccessGrant{user_id: user.id, project_id: project.id, role: role}, attrs)
    )

    Access.scope(user)
  end

  defp unit_leader do
    {:ok, unit} = Ixway.Org.create_unit(%{name: "Unit #{System.unique_integer([:positive])}"})
    user = user_fixture(%{role: "leader", people_read: true})
    user = Repo.update!(Ecto.Changeset.change(user, unit_scoped: true))
    Repo.insert!(%UnitGrant{user_id: user.id, org_unit_id: unit.id})
    Access.scope(user)
  end
end
