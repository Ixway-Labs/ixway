defmodule Ixway.Efficiency.DetectionTest do
  @moduledoc "Which projects Ixway analyzes, and what turning detection off deletes (ADR-0305)."
  use Ixway.DataCase, async: false

  alias Ixway.{Access, AccountsFixtures, Efficiency, EfficiencyFixtures, SettingsFixtures}
  alias Ixway.Accounts.AccessAudit
  alias Ixway.Efficiency.{Detection, Dispatch, Finding, Issue, Purge, Retention, Run, Scan, Scans}
  alias Ixway.Operator.Settings

  @setting "efficiency.detection"
  @stored [Finding, Issue, Run, Scan]

  setup do
    source =
      SettingsFixtures.preserve_cached_settings([
        @setting,
        "query.enabled",
        "insights.individual_level",
        "insights.min_group_size"
      ])

    owner =
      %{role: "owner"}
      |> AccountsFixtures.user_fixture()
      |> AccountsFixtures.authenticated_fixture()
      |> Access.scope()

    %{owner: owner, source: source, f: EfficiencyFixtures.seed()}
  end

  defp put(ctx, key \\ @setting, value), do: {:ok, _} = Settings.put(key, value, nil, ctx.source)

  defp scan do
    Dispatch.run("incremental")
    for scan <- Repo.all(Scan), do: assert(:ok = Scans.perform(scan.id, scan.revision))
  end

  test "a new installation analyzes every active project nobody turned off", ctx do
    assert Detection.mode() == "all"
    assert Detection.state(ctx.f.project.id) == :on
    scan()
    assert [finding] = Repo.all(Finding)
    assert finding.project_id == ctx.f.project.id
    # Nobody asked for it, so nobody is named as having done it.
    assert Repo.all(from r in Run, select: r.actor_id, distinct: true) == [nil]
  end

  test "`selected` analyzes only the projects somebody turned on", ctx do
    put(ctx, "selected")
    chosen = EfficiencyFixtures.seed()
    assert Detection.state(ctx.f.project.id) == :not_selected

    assert {:error, :detection_off} = Efficiency.enqueue(ctx.owner, ctx.f.project.id)
    assert {:ok, _} = Efficiency.configure_schedule(ctx.owner, chosen.project.id, enabled: true)

    scan()
    assert Repo.all(from f in Finding, select: f.project_id) == [chosen.project.id]
  end

  test "detection ignores every setting that only decides who may see results", ctx do
    put(ctx, "query.enabled", false)
    put(ctx, "insights.individual_level", false)
    put(ctx, "insights.min_group_size", 10)
    scan()
    assert Repo.aggregate(Finding, :count) == 1
    assert {:ok, []} = Efficiency.list(ctx.owner)
  end

  test "keys and projects in privacy mode are never read, and lose what was stored", ctx do
    private_key = EfficiencyFixtures.seed(project: ctx.f.project)
    private_project = EfficiencyFixtures.seed()

    Repo.update_all(
      from(k in "virtual_keys", where: k.id == type(^private_key.key.id, :binary_id)),
      set: [privacy_mode: true]
    )

    Repo.update!(Ecto.Changeset.change(private_project.project, privacy_mode: true))
    assert Detection.state(private_project.project.id) == :private
    scan()
    assert Repo.all(from f in Finding, select: f.virtual_key_id) == [ctx.f.key.id]
    refute Repo.exists?(from s in Scan, where: s.project_id == ^private_project.project.id)

    Repo.update_all(from(k in "virtual_keys", where: k.id == type(^ctx.f.key.id, :binary_id)),
      set: [privacy_mode: true]
    )

    Retention.sweep()
    refute Repo.exists?(Finding)
    Retention.sweep()
    refute Repo.exists?(Issue)
  end

  test "a project that turns private stops describing its traffic", ctx do
    scan()
    id = ctx.f.project.id

    {:ok, %{schedule: %{last_incremental_end: %DateTime{}}, scans: [_ | _]}} =
      Efficiency.coverage(ctx.owner, id)

    put(ctx, "off")
    assert {:ok, off} = Efficiency.coverage(ctx.owner, id)
    assert %{detection: :organization_off, schedule: nil, scans: []} = off
    put(ctx, "all")

    project = Repo.reload!(ctx.f.project)
    Repo.update!(Ecto.Changeset.change(project, privacy_mode: true))
    assert {:ok, private} = Efficiency.coverage(ctx.owner, id)
    assert %{detection: :private, schedule: nil, scans: [], progress_visible: false} = private

    Retention.sweep()
    for schema <- [Finding, Run, Scan], do: refute(Repo.exists?(schema), inspect(schema))

    Repo.delete_all(Oban.Job)
    Repo.update!(Ecto.Changeset.change(Repo.reload!(project), privacy_mode: false))
    scan()
    assert Repo.aggregate(Finding, :count) == 1
  end

  test "a scan queued before two switches off cannot leave a result behind", ctx do
    Dispatch.run("incremental")
    [scan | _] = Repo.all(Scan)
    put(ctx, "off")
    put(ctx, "all")
    refute Detection.storable?(ctx.f.project.id)
    assert {:discard, :forbidden} = Scans.perform(scan.id, scan.revision)
    assert {:error, :forbidden} = Efficiency.analyze(ctx.owner, ctx.f.project.id)
    put(ctx, "off")
    assert %{failure: 0} = Oban.drain_queue(queue: :efficiency)
    for schema <- @stored, do: refute(Repo.exists?(schema), inspect(schema))
  end

  test "dispatch pages through projects and says where to continue", ctx do
    for _ <- 1..101 do
      {:ok, _} =
        Ixway.Execution.create_project(%{name: "Idle", slug: "idle-#{Ecto.UUID.generate()}"})
    end

    after_id = Dispatch.run("incremental")
    assert is_binary(after_id)
    assert after_id in Detection.projects(nil, 100)
    assert Dispatch.run("incremental", after_id) == nil
    # Both pages together reach the one project with requests, once per type.
    scans = Repo.all(Scan)
    assert Enum.uniq(Enum.map(scans, & &1.project_id)) == [ctx.f.project.id]
    assert length(scans) == length(Efficiency.Method.all())
  end

  test "switching off hides results at once and deletes them all", ctx do
    scan()
    [finding] = Repo.all(Finding)

    {:ok, _} =
      Efficiency.review(ctx.owner, finding.id, %{
        expected_revision: 0,
        status: "reviewed",
        rationale: "Needed"
      })

    refute Purge.pending?()
    put(ctx, "off")
    assert Purge.pending?()
    assert {:ok, []} = Efficiency.list(ctx.owner)
    assert {:error, _} = Efficiency.get(ctx.owner, finding.id)
    assert {:error, :detection_off} = Efficiency.enqueue(ctx.owner, ctx.f.project.id)
    assert Dispatch.run("incremental") == nil

    # On again before the deletion ran: it still finishes before a new scan.
    put(ctx, "all")
    assert Dispatch.run("incremental") == nil
    assert {:error, :busy} = Efficiency.enqueue(ctx.owner, ctx.f.project.id)

    assert %{failure: 0} = Oban.drain_queue(queue: :efficiency)
    for schema <- @stored, do: refute(Repo.exists?(schema), "#{inspect(schema)} left behind")
    refute Repo.exists?(from r in "efficiency_occurrences", select: 1)
    refute Repo.exists?(from r in "efficiency_reviews", select: 1)

    assert Repo.exists?(
             from a in AccessAudit,
               where: a.action == "efficiency_purge" and a.actor_type == "detection"
           )

    scan()
    assert Repo.aggregate(Finding, :count) == 1
  end

  test "a failing deletion is retried at least hourly" do
    assert Purge.backoff(%Oban.Job{attempt: 1}) == 15
    assert Purge.backoff(%Oban.Job{attempt: 500}) == 3_600
  end

  test "a deletion unfinished after an hour is reported until it finishes", ctx do
    put(ctx, "off")
    now = DateTime.utc_now()
    assert Purge.overdue_since(now) == nil
    assert Purge.overdue_since(DateTime.add(now, 3_500)) == nil
    assert %DateTime{} = Purge.overdue_since(DateTime.add(now, 3_700))

    assert %{failure: 0} = Oban.drain_queue(queue: :efficiency)
    assert Purge.overdue_since(DateTime.add(now, 3_700)) == nil
  end

  test "a page read before the switch went off cannot be stored after it", ctx do
    Dispatch.run("incremental")
    [scan | _] = Repo.all(Scan)
    put(ctx, "off")
    assert {:discard, :forbidden} = Scans.perform(scan.id, scan.revision)
    refute Repo.exists?(Finding)

    assert {:error, :forbidden} =
             Detection.commit(ctx.f.project.id, fn -> flunk("ran while off") end)
  end

  test "the environment turning detection off is noticed by the next dispatch", ctx do
    scan()
    Repo.delete_all(Oban.Job)
    put(ctx, "off")
    Repo.delete_all(Oban.Job)
    Dispatch.run("incremental")
    assert Purge.pending?()
  end

  test "the detection identity holds no access of its own" do
    assert Access.current(Detection.actor()) == nil
    refute Access.allowed?(Detection.actor(), :aggregate_read, nil)
    refute Efficiency.Rollup.admitted?(Detection.actor())
    assert {:ok, []} = Efficiency.list(Detection.actor())
  end
end
