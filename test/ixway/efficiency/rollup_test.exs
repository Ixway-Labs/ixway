defmodule Ixway.Efficiency.RollupTest do
  @moduledoc "Who sees organization roll-ups, and what they give away (ADR-0304)."
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Automation, EfficiencyFixtures, SettingsFixtures}
  alias Ixway.Accounts.{AccessGrant, UnitGrant}
  alias Ixway.Efficiency.{Dispatch, Purge, Rollup, Scan, Scans, Schedule}
  alias Ixway.Operator.Settings

  setup do
    source =
      SettingsFixtures.preserve_cached_settings(
        ~w(efficiency.detection query.enabled insights.individual_level insights.min_group_size)
      )

    owner =
      %{role: "owner"} |> user_fixture() |> authenticated_fixture() |> Access.scope()

    %{owner: owner, source: source, project: EfficiencyFixtures.seed().project}
  end

  # `count` people with a replay finding on `harness`, then `idle` with none.
  defp people(project, harness, count, idle \\ 0) do
    for n <- 1..(count + idle)//1 do
      user = user_fixture(%{role: "member"})
      Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})
      requests = if n <= count, do: 4, else: 1

      seed =
        EfficiencyFixtures.seed(
          project: project,
          caller: Access.scope(user),
          requests: requests
        )

      Repo.update_all(
        from(s in "sessions", where: s.virtual_key_id == type(^seed.key.id, :binary_id)),
        set: [harness: harness]
      )

      %{user: user, key: seed.key}
    end
  end

  defp scan do
    Dispatch.run("incremental")
    finish_scans()
  end

  # A scan reads one page at a time; only a finished one counts.
  defp finish_scans do
    case Repo.all(from s in Scan, where: s.status in ["pending", "running"]) do
      [] ->
        :ok

      scans ->
        for scan <- scans, do: assert(:ok = Scans.perform(scan.id, scan.revision))
        finish_scans()
    end
  end

  defp rows(caller) do
    # Rows stand for whole days, so today's findings show from tomorrow.
    {:ok, %{rows: rows}} = Rollup.read(caller, DateTime.add(DateTime.utc_now(), 1, :day))
    for row <- rows, row.type_id == "ixway.tool_result_replay", do: row
  end

  test "a row needs five people and a quarter of those active, and rounds both", ctx do
    people(ctx.project, "claude_code", 7, 3)
    people(ctx.project, "codex", 4, 3)
    scan()

    # Seven of ten reads "5 or more, half to three quarters".
    # Four people on Codex leave no trace.
    assert [row] = rows(ctx.owner)

    assert row == %{
             type_id: "ixway.tool_result_replay",
             harness: "claude_code",
             people: 5,
             share: :half
           }

    # The floor moves in fives: stepping it by one says nothing new.
    {:ok, _} = Settings.put("insights.min_group_size", 5, nil, ctx.source)
    assert [%{people: 5}] = rows(ctx.owner)

    for size <- [6, 8, 10] do
      {:ok, _} = Settings.put("insights.min_group_size", size, nil, ctx.source)
      assert {:ok, %{least_people: 10}} = Rollup.read(ctx.owner)
      assert rows(ctx.owner) == []
    end
  end

  test "five of twenty-one people are fewer than a quarter", ctx do
    people(ctx.project, "opencode", 5, 15)
    scan()
    assert [%{share: :quarter}] = rows(ctx.owner)
    people(ctx.project, "opencode", 0, 1)
    assert rows(ctx.owner) == []
  end

  test "a row is withheld while nearly everybody has the finding", ctx do
    people(ctx.project, "claude_code", 5, 2)
    scan()
    assert rows(ctx.owner) == []

    people(ctx.project, "claude_code", 0, 1)
    assert [%{people: 5}] = rows(ctx.owner)
  end

  test "people in projects nobody analyzes do not count as unaffected", ctx do
    people(ctx.project, "claude_code", 5)
    other = EfficiencyFixtures.seed().project
    people(other, "claude_code", 0, 3)
    scan()
    assert [%{people: 5}] = rows(ctx.owner)

    Repo.update_all(from(s in Schedule, where: s.project_id == ^other.id), set: [enabled: false])
    assert rows(ctx.owner) == []

    # Switched on again, it counts only once a scan finished before the cutoff.
    Repo.update_all(Schedule, set: [enabled: nil])
    other_scans = from(s in Scan, where: s.project_id == ^other.id)
    Repo.update_all(other_scans, set: [completed_at: DateTime.add(DateTime.utc_now(), 1, :day)])
    assert rows(ctx.owner) == []
    Repo.update_all(other_scans, set: [completed_at: nil, status: "pending"])
    assert rows(ctx.owner) == []
    Repo.update_all(other_scans, set: [completed_at: DateTime.utc_now(), status: "complete"])
    assert [%{people: 5}] = rows(ctx.owner)

    # Under "selected" a project counts only once somebody turned it on.
    {:ok, _} = Settings.put("efficiency.detection", "selected", nil, ctx.source)
    Repo.update_all(Schedule, set: [enabled: nil])
    assert rows(ctx.owner) == []
    Repo.update_all(Schedule, set: [enabled: true])
    assert [%{people: 5}] = rows(ctx.owner)
  end

  test "a row does not move during the day", ctx do
    people(ctx.project, "claude_code", 5, 3)
    scan()
    assert {:ok, %{rows: []}} = Rollup.read(ctx.owner)
    assert [_] = rows(ctx.owner)

    Purge.request()
    assert rows(ctx.owner) == [], "a deletion under way hides every row"
  end

  test "keys in privacy mode, shared keys and extra keys do not make up the number", ctx do
    [first | rest] = people(ctx.project, "claude_code", 5, 3)
    EfficiencyFixtures.seed(project: ctx.project, caller: Access.scope(hd(rest).user))
    scan()
    assert [%{people: 5}] = rows(ctx.owner)

    Repo.update_all(from(k in "virtual_keys", where: k.id == type(^first.key.id, :binary_id)),
      set: [privacy_mode: true]
    )

    assert rows(ctx.owner) == []
  end

  test "only readers of the whole organization are admitted", ctx do
    {:ok, unit} = Ixway.Org.create_unit(%{name: "Unit"})
    scoped = user_fixture(%{role: "leader", people_read: true})
    scoped = Repo.update!(Ecto.Changeset.change(scoped, unit_scoped: true))
    Repo.insert!(%UnitGrant{user_id: scoped.id, org_unit_id: unit.id})

    {:ok, _identity, token} =
      Automation.create(ctx.owner, %{
        name: "reader",
        actions: ["aggregate_read", "query_read"],
        project_ids: [ctx.project.id],
        global: false,
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    granted = fn role ->
      user = user_fixture(%{role: "member"})

      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: ctx.project.id,
        role: role,
        people_read: true
      })

      Access.scope(user)
    end

    for role <- ~w(owner operator leader finance security_admin) do
      caller = Access.scope(user_fixture(%{role: role, people_read: false}))
      assert {:ok, _} = Rollup.read(caller), role
    end

    refused = [
      member: Access.scope(user_fixture(%{role: "member"})),
      analyst: granted.("analyst"),
      project_admin: granted.("project_admin"),
      unit_leader: Access.scope(scoped),
      service: Automation.authenticate(token),
      nobody: nil
    ]

    for {name, caller} <- refused,
        do: assert({:error, :forbidden} = Rollup.read(caller), inspect(name))
  end

  test "the organization view survives the individual-level switch but not the off switches",
       ctx do
    {:ok, _} = Settings.put("insights.individual_level", false, nil, ctx.source)
    assert {:ok, _} = Rollup.read(ctx.owner)

    for {key, value, back} <- [
          {"query.enabled", false, true},
          {"efficiency.detection", "off", "all"}
        ] do
      {:ok, _} = Settings.put(key, value, nil, ctx.source)
      assert {:error, :forbidden} = Rollup.read(ctx.owner)
      {:ok, _} = Settings.put(key, back, nil, ctx.source)
    end
  end
end
