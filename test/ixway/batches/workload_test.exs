defmodule Ixway.Batches.WorkloadTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  import Ixway.BatchesFixtures
  alias Ixway.{Access, Batches}
  alias Ixway.Accounts.Scope
  alias Ixway.Batches.{Batch, Item, Queue, Visibility, Workload}
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    Settings.put("routing.batches_enabled", true)
    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    a = project_fixture("Alpha")
    b = project_fixture("Beta")
    member = user_fixture(%{role: "member"})
    grant = grant_fixture(member, a, "member")
    grant_fixture(member, b, "member")
    %{a: a, b: b, member: member, grant: grant, scope: Scope.for_user(member)}
  end

  test "my jobs uses custody, never issuer identity or broad operator read powers", ctx do
    own = personal_key_fixture(ctx.member, ctx.a)
    mine = batch_fixture(own, "Mine")
    other = user_fixture(%{role: "member"})
    grant_fixture(other, ctx.a, "member")
    theirs = batch_fixture(personal_key_fixture(other, ctx.a), "Theirs")
    {:ok, system, token} = Keys.create_key(%{name: "System", project_id: ctx.a.id})
    batch_fixture({system, token}, "System job")
    {:ok, snapshot} = Queue.browse(ctx.scope, :mine, %{})
    assert [mine.id] == ids(snapshot)
    refute inspect(snapshot) =~ "Theirs"
    refute inspect(snapshot) =~ "PRIVATE-QUEUE-PROMPT"
    assert {:error, :forbidden} = Queue.command(ctx.scope, theirs.id, :cancel, :mine)
    assert :ok = Queue.command(ctx.scope, mine.id, :pause, :mine)
    refute is_nil(Repo.get!(Batch, mine.id).paused_at)
    {:ok, only_mine} = Queue.browse(ctx.scope, :mine, %{"batch" => theirs.id})
    assert only_mine.selection.rows == []
    owner = user_fixture(%{role: "owner"}) |> Scope.for_user()
    assert {:ok, %{item_count: 0}} = Queue.browse(owner, :mine, %{})
  end

  test "customer cards group a job while operations preserves individual claim turns", ctx do
    requests =
      for n <- 1..3,
          do: %{
            "custom_id" => "part-#{n}",
            "path" => "/v1/messages",
            "body" => %{"model" => "local"}
          }

    batch =
      batch_fixture(personal_key_fixture(ctx.member, ctx.a), "One import", %{
        "requests" => requests
      })

    {:ok, mine} = Queue.browse(ctx.scope, :mine, %{})
    assert [%{count: 3, batch_ids: [id], turn: nil}] = mine.lanes.ready
    assert id == batch.id
    {:ok, operations} = Queue.snapshot(Access.deployment_operator())
    assert Enum.map(operations.lanes.ready, & &1.turn) == [1, 2, 3]

    assert Enum.map(operations.lanes.ready, & &1.first.custom_id) == [
             "part-1",
             "part-2",
             "part-3"
           ]
  end

  test "service custodians see their application's accepted work without adopting the issuer",
       ctx do
    admin = user_fixture(%{role: "project_admin"})
    grant_fixture(admin, ctx.a, "project_admin")

    {:ok, key, token} =
      Keys.create_key(Scope.for_user(admin), %{
        name: "App runner",
        project_id: ctx.a.id,
        custody_kind: "service",
        service_custodian_user_id: ctx.member.id
      })

    batch = batch_fixture({key, token}, "Nightly import")
    {:ok, mine} = Queue.browse(ctx.scope, :mine, %{})
    assert ids(mine) == [batch.id]
    {:ok, issuer} = Queue.browse(Scope.for_user(admin), :mine, %{})
    assert issuer.item_count == 0
  end

  test "project metadata and delegated controls require separate current disclosures", ctx do
    batch = batch_fixture(personal_key_fixture(ctx.member, ctx.a), "Team task")
    admin = user_fixture(%{role: "project_admin"})
    grant = grant_fixture(admin, ctx.a, "project_admin", %{people_read: false})
    scope = Scope.for_user(admin)
    assert {:ok, %{item_count: 0}} = Queue.browse(scope, :project, %{})
    assert {:error, :forbidden} = Queue.command(scope, batch.id, :pause, :project)
    Repo.update!(change(grant, people_read: true))
    {:ok, snapshot} = Queue.browse(scope, :project, %{})
    assert ids(snapshot) == [batch.id]
    assert :ok = Queue.command(scope, batch.id, :pause, :project)
    Repo.delete!(grant)
    assert {:ok, %{item_count: 0}} = Queue.browse(scope, :project, %{})
    assert {:error, :forbidden} = Queue.command(scope, batch.id, :cancel, :project)
  end

  test "grant revocation withdraws held scope access and regrant restores current custody", ctx do
    pair = personal_key_fixture(ctx.member, ctx.a)
    batch = batch_fixture(pair, "Revocable")
    stale = ctx.scope
    Repo.delete!(ctx.grant)
    assert {:ok, %{item_count: 0}} = Queue.browse(stale, :mine, %{})
    assert {:error, :forbidden} = Queue.command(stale, batch.id, :run_now, :mine)
    grant_fixture(ctx.member, ctx.a, "member")
    assert :ok = Queue.command(stale, batch.id, :pause, :mine)
    {:ok, restored} = Queue.browse(stale, :mine, %{})
    assert ids(restored) == [batch.id]
  end

  test "financial and project aggregate reports contain progress but no job identifiers", ctx do
    batch = batch_fixture(personal_key_fixture(ctx.member, ctx.a), "Secret-job-name")
    batch_fixture(personal_key_fixture(ctx.member, ctx.b), "Beta job")
    Repo.update_all(from(i in Item, where: i.batch_id == ^batch.id), set: [state: "completed"])
    finance = user_fixture(%{role: "finance", people_read: false}) |> Scope.for_user()
    report = Workload.snapshot(finance)
    assert Enum.find(report.projects, &(&1.id == ctx.a.id)).completed == 1
    refute inspect(report) =~ "Secret-job-name"
    refute inspect(report) =~ "local-model"
    assert Enum.all?(report.projects, &(not &1.metadata))
    analyst = user_fixture(%{role: "analyst"})
    grant_fixture(analyst, ctx.a, "analyst")
    assert [%{id: id, completed: 1}] = Workload.snapshot(Scope.for_user(analyst)).projects
    assert id == ctx.a.id
    assert Workload.snapshot(ctx.scope).projects == []
  end

  test "a window counts outcomes whose status changed inside it; backlog stays current", ctx do
    now = DateTime.utc_now()
    pair = personal_key_fixture(ctx.member, ctx.a)
    old = batch_fixture(pair, "Submitted three days ago")
    recent = batch_fixture(pair, "Submitted two days ago")
    batch_fixture(pair, "Still pending")
    set_batch(old, inserted_at: DateTime.add(now, -3, :day))
    set_batch(recent, inserted_at: DateTime.add(now, -2, :day))
    # Finished three days ago: inside 7d, outside 24h.
    set_items(old, state: "completed", updated_at: DateTime.add(now, -3, :day))
    # Submitted two days ago, failed two hours ago: inside both windows.
    set_items(recent, state: "failed", updated_at: DateTime.add(now, -2, :hour))
    finance = user_fixture(%{role: "finance", people_read: false}) |> Scope.for_user()

    week = project(Workload.snapshot(finance, now), ctx.a)
    assert {week.completed, week.failed, week.pending} == {1, 1, 1}

    assert project(Workload.snapshot(finance, now, {DateTime.add(now, -7, :day), nil}), ctx.a) ==
             week

    day = project(Workload.snapshot(finance, now, {DateTime.add(now, -1, :day), nil}), ctx.a)
    assert {day.completed, day.failed, day.pending} == {0, 1, 1}

    # A closed range excludes what changed after its end.
    closed =
      Workload.snapshot(finance, now, {DateTime.add(now, -4, :day), DateTime.add(now, -1, :day)})

    assert {project(closed, ctx.a).completed, project(closed, ctx.a).failed} == {1, 0}
    assert Workload.retention_days() == 7

    # The window narrows outcomes only; it never widens who may read them.
    assert Workload.snapshot(ctx.scope, now, {DateTime.add(now, -1, :day), nil}).projects == []
  end

  defp project(report, project), do: Enum.find(report.projects, &(&1.id == project.id))

  defp set_batch(batch, set),
    do: Repo.update_all(from(b in Batch, where: b.id == ^batch.id), set: set)

  defp set_items(batch, set),
    do: Repo.update_all(from(i in Item, where: i.batch_id == ^batch.id), set: set)

  test "disabled projects withdraw scoped reads while operators retain known work", ctx do
    batch = batch_fixture(personal_key_fixture(ctx.member, ctx.a), "Disabled project job")
    Repo.update!(change(ctx.a, status: "disabled"))
    assert {:ok, %{item_count: 0}} = Queue.browse(ctx.scope, :mine, %{})
    {:ok, operations} = Queue.snapshot(Access.deployment_operator())
    assert ids(operations) == [batch.id]
    assert hd(operations.lanes.ready).first.project_status == "disabled"
    assert :ok = Queue.command(Access.deployment_operator(), batch.id, :cancel)
    {:ok, finished} = Queue.snapshot(Access.deployment_operator())
    assert hd(finished.recent).id == batch.id
  end

  test "unit grants cannot disclose a whole project's durable work", ctx do
    batch_fixture(personal_key_fixture(ctx.member, ctx.a), "Other unit's job")
    {:ok, unit} = Ixway.Org.create_unit(%{name: "Limited unit"})
    leader = user_fixture(%{role: "leader"}) |> change(unit_scoped: true) |> Repo.update!()
    {:ok, _} = Access.put_unit_grant(Access.deployment_operator(), leader.id, unit.id)
    # Even an overlapping project grant cannot stand in for absent unit facts.
    grant_fixture(leader, ctx.a, "analyst", %{people_read: true})
    scope = Scope.for_user(leader)
    assert Visibility.unit_limited?(scope)
    assert %{projects: [], unit_limited: true} = Workload.snapshot(scope)
    assert {:ok, %{item_count: 0}} = Queue.browse(scope, :project, %{})
  end

  test "filters run before the cap; direct lookup and recent outcomes survive clipping", ctx do
    batch = batch_fixture(personal_key_fixture(ctx.member, ctx.a), "Mass work")
    item = Repo.get_by!(Item, batch_id: batch.id)
    now = DateTime.utc_now()

    Repo.insert_all(
      Item,
      for(
        n <- 1..2_000,
        do: %{
          id: Ecto.UUID.generate(),
          batch_id: batch.id,
          custom_id: "extra-#{n}",
          requested_model: "local-model",
          state: "pending",
          position: n,
          job_id: item.job_id,
          inserted_at: now,
          updated_at: now
        }
      )
    )

    target = batch_fixture(personal_key_fixture(ctx.member, ctx.b), "Find-this-job")
    operator = Access.deployment_operator()
    assert {:ok, %{clipped: true}} = Queue.browse(operator, :operations, %{})

    {:ok, filtered} =
      Queue.browse(operator, :operations, %{
        "q" => "Find-this-job",
        "batch" => target.id,
        "lane" => "ready"
      })

    assert filtered.item_count == 1
    assert ids(filtered) == [target.id]
    refute filtered.order_complete
    assert hd(filtered.selection.rows).batch_id == target.id
    {:ok, direct} = Queue.browse(operator, :operations, %{"batch" => target.id})
    assert direct.clipped
    assert hd(direct.selection.rows).batch_id == target.id

    Repo.update_all(from(i in Item, where: i.batch_id == ^target.id),
      set: [state: "failed", error: "worker_terminated"]
    )

    {:ok, recent} = Queue.browse(operator, :operations, %{"batch" => target.id})
    assert [%{id: id, counts: %{"failed" => 1}}] = recent.recent
    assert id == target.id
    assert hd(recent.selection.rows).lane == :finished
    refute inspect(recent) =~ "PRIVATE-QUEUE-PROMPT"
  end

  test "collection selection represents the group, native cancellation remains attention", ctx do
    pair = personal_key_fixture(ctx.member, ctx.a)
    extra = %{"queue" => %{"min_items" => 8, "max_wait_seconds" => 300}}
    a = batch_fixture(pair, "Collect-a", extra)
    b = batch_fixture(pair, "Collect-b", extra)
    {:ok, board} = Queue.browse(ctx.scope, :mine, %{})
    [card] = board.lanes.collecting
    assert card.count == 2
    {:ok, group} = Queue.browse(ctx.scope, :mine, %{"group" => card.first.collection_key})
    assert group.selection.kind == :group
    assert Enum.sort(Enum.map(group.selection.rows, & &1.batch_id)) == Enum.sort([a.id, b.id])
    assert group.control == :permission

    Repo.update_all(from(x in Batch, where: x.id == ^a.id),
      set: [
        execution: %{"mode" => "native", "state" => "processing"},
        cancelled_at: DateTime.utc_now(:second)
      ]
    )

    Repo.update_all(from(i in Item, where: i.batch_id == ^a.id), set: [state: "running"])
    {:ok, cancelled} = Queue.browse(ctx.scope, :mine, %{"lane" => "attention"})
    assert hd(cancelled.lanes.attention).first.batch_id == a.id
  end

  test "missing role, expired assurance and read-only runtime have distinct reasons", ctx do
    {key, _} = personal_key_fixture(ctx.member, ctx.a)
    assert Visibility.control(ctx.scope, key.id, :mine) == :ok
    security = user_fixture(%{role: "security_admin"}) |> Scope.for_user()
    assert Visibility.control(security, key.id, :operations) == :permission

    Repo.update_all(
      from(t in Ixway.Accounts.UserToken, where: t.id == ^ctx.member.auth_session_id),
      set: [mfa_verified_at: DateTime.add(DateTime.utc_now(:second), -7201)]
    )

    assert Visibility.control(ctx.scope, key.id, :mine) == :authentication
    old = Application.get_env(:ixway, :demo_runtime)
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})

    on_exit(fn ->
      if old,
        do: Application.put_env(:ixway, :demo_runtime, old),
        else: Application.delete_env(:ixway, :demo_runtime)
    end)

    assert Visibility.control(ctx.scope, key.id, :mine) == :read_only
  end

  test "job names are optional bounded metadata and participate in idempotency", ctx do
    {key, token} = pair = personal_key_fixture(ctx.member, ctx.a)
    batch = batch_fixture(pair, "My nightly report")
    assert {:ok, %{name: "My nightly report"}} = Batches.fetch(key.id, batch.id)

    for name <- ["", "   ", 12, String.duplicate("é", 65)] do
      assert {:error, :invalid_request} =
               Batches.submit(key, token, %{
                 "name" => name,
                 "idempotency_key" => Ecto.UUID.generate(),
                 "requests" => [
                   %{"custom_id" => "x", "path" => "/v1/messages", "body" => %{"model" => "m"}}
                 ]
               })
    end
  end

  defp ids(snapshot),
    do:
      snapshot.lanes
      |> Map.values()
      |> List.flatten()
      |> Enum.flat_map(& &1.batch_ids)
      |> Enum.uniq()
end
