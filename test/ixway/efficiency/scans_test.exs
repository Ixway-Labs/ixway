defmodule Ixway.Efficiency.ScansTest do
  use Ixway.DataCase, async: false
  alias Ixway.{Access, AccountsFixtures, Efficiency, EfficiencyFixtures, SettingsFixtures}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, User}

  alias Ixway.Efficiency.{
    Dispatch,
    Finding,
    Occurrence,
    Retention,
    RetentionWorker,
    Run,
    Scan,
    Scans,
    Schedule,
    Worker
  }

  alias Ixway.Observe.{ContentBlock, RequestRecord}
  alias Ixway.Operator.Settings

  # A schedule runs one scan per registered type; these tests follow replay's,
  # whose options predate `type_id`.
  defp replay_scans, do: from(s in Scan, where: is_nil(fragment("?->>'type_id'", s.options)))

  setup do
    caller = AccountsFixtures.user_fixture(%{role: "owner"}) |> Access.scope()
    f = EfficiencyFixtures.seed(caller: caller)
    %{caller: caller, f: f}
  end

  test "manual pages cross the threshold and atomically checkpoint without duplicate occurrences",
       %{caller: caller, f: f} do
    assert {:ok, job} =
             Efficiency.enqueue(caller, f.project.id,
               since: f.since,
               until: f.until,
               request_limit: 1
             )

    id = job.args["scan_id"]
    assert :ok = Worker.perform(job)
    scan = Repo.get!(Scan, id)
    assert scan.pages == 1
    assert scan.revision == 1
    assert scan.status == "running"
    assert Repo.aggregate(Finding, :count) == 1
    assert Repo.aggregate(Occurrence, :count) == 4
    assert_enqueued(worker: Worker, args: %{scan_id: id, page_revision: 1})
    assert :ok = Worker.perform(job)
    assert Repo.get!(Scan, id).pages == 1
    finish(id)
    assert Repo.get!(Scan, id).requests == 4
    assert Repo.get!(Scan, id).positions == 4
    assert Repo.aggregate(Occurrence, :count) == 4
  end

  test "recurring scans outlive the person who turned them on, and are audited as detection", %{
    caller: caller,
    f: f
  } do
    assert {:ok, %{enabled: true}} =
             Efficiency.configure_schedule(caller, f.project.id,
               enabled: true,
               expected_revision: 0
             )

    scan = Repo.one!(from s in replay_scans(), where: s.project_id == ^f.project.id)
    Repo.update_all(from(u in User, where: u.id == ^caller.actor_id), set: [status: "suspended"])
    assert :ok = Scans.perform(scan.id, 0)
    assert Repo.get!(Scan, scan.id).status == "complete"
    assert Repo.aggregate(Finding, :count) == 1
    assert Repo.one!(Run).actor_id == nil

    assert [%{actor_type: "detection", actor_id: nil, outcome: "allowed"}] =
             Repo.all(
               from a in AccessAudit,
                 where: a.action == "efficiency_scan",
                 where: fragment("?->>'project_id'", a.metadata) == ^f.project.id
             )

    assert Repo.exists?(
             from a in AccessAudit,
               where: a.action == "efficiency_schedule" and a.actor_id == ^caller.actor_id
           )
  end

  test "pause invalidates queued pages and enable compares current revision", %{
    caller: caller,
    f: f
  } do
    assert {:ok, %{revision: 1}} =
             Efficiency.configure_schedule(caller, f.project.id, enabled: true)

    scan = Repo.one!(replay_scans())

    assert {:error, :conflict} =
             Efficiency.configure_schedule(caller, f.project.id,
               enabled: false,
               expected_revision: 0
             )

    assert {:ok, %{revision: 2, enabled: false}} =
             Efficiency.configure_schedule(caller, f.project.id,
               enabled: false,
               expected_revision: 1
             )

    assert :ok = Scans.perform(scan.id, 0)
    assert Repo.get!(Scan, scan.id).status == "blocked"
    assert Repo.aggregate(Finding, :count) == 0
    Dispatch.run("refresh")
    assert Repo.aggregate(replay_scans(), :count) == 1
  end

  test "an unchanged project costs no scan, lock or audit entry", %{caller: caller, f: f} do
    {:ok, _} = Efficiency.configure_schedule(caller, f.project.id, enabled: true)
    finish_all()
    audits = Repo.aggregate(AccessAudit, :count)
    scans = Repo.aggregate(Scan, :count)

    assert nil == Dispatch.run("incremental")
    assert nil == Dispatch.run("refresh")
    assert Repo.aggregate(AccessAudit, :count) == audits
    assert Repo.aggregate(Scan, :count) == scans
  end

  test "nightly rereads from the earliest late request and preserves dismissal", %{
    caller: caller,
    f: f
  } do
    {:ok, _} = Efficiency.configure_schedule(caller, f.project.id, enabled: true)
    finish_all()
    [finding] = Repo.all(Finding)

    {:ok, _} =
      Efficiency.review(caller, finding.id, %{
        expected_revision: 0,
        status: "dismissed",
        rationale: "Necessary reference"
      })

    [_first, second | _] = Enum.sort_by(Repo.all(RequestRecord), & &1.requested_at)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^second.id),
      set: [derived_at: DateTime.add(second.requested_at, 2 * 3600)]
    )

    Repo.update_all(from(c in ContentBlock, where: c.block_type == "tool_result"),
      set: [token_len: 42, tokenizer: "fixture@2"]
    )

    Dispatch.run("refresh")
    Dispatch.run("refresh")
    refresh = Repo.one!(from s in replay_scans(), where: s.mode == "refresh")
    assert refresh.selection_start == second.requested_at
    finish_all()
    assert Repo.get!(Scan, refresh.id).requests == 3
    assert Repo.get!(Finding, finding.id).review_state == "dismissed"
    assert Enum.all?(Repo.all(Occurrence), &(&1.local_tokens == 42))
    assert Repo.get_by!(Schedule, project_id: f.project.id).last_refresh_at
  end

  test "finishing a slower method cannot rewind the shared incremental watermark", ctx do
    {:ok, _} = Efficiency.configure_schedule(ctx.caller, ctx.f.project.id, enabled: true)
    slow = Repo.one!(replay_scans())
    [fast | _] = Repo.all(from s in Scan, where: s.id != ^slow.id)
    finish(fast.id)

    # A later visit starts the fast method again while replay's first page is queued.
    now = DateTime.add(slow.window_end, 10)
    request = Repo.one!(from r in RequestRecord, limit: 1)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^request.id),
      set: [requested_at: DateTime.add(now, -1)]
    )

    Dispatch.run("incremental", nil, now)
    next = Repo.one!(from s in Scan, where: s.window_end == ^now)
    finish(next.id)
    finish(slow.id)

    assert Repo.get!(Schedule, slow.schedule_id).last_incremental_end == now
    later = DateTime.add(now, 1)
    Dispatch.run("incremental", nil, later)
    catch_up = Repo.one!(from s in replay_scans(), where: s.window_end == ^later)
    assert catch_up.selection_start == DateTime.add(slow.window_end, -3600)
  end

  test "reader failure does not advance progress or publish a completed scan", %{
    caller: caller,
    f: f
  } do
    {:ok, job} =
      Efficiency.enqueue(caller, f.project.id,
        since: f.since,
        until: f.until,
        metadata_byte_limit: 4096
      )

    assert {:error, :insufficient_metadata_budget} = Worker.perform(job)
    scan = Repo.get!(Scan, job.args["scan_id"])
    assert scan.revision == 0
    assert scan.cursor == nil
    assert scan.completed_at == nil
    assert Repo.aggregate(Finding, :count) == 0
  end

  test "project coverage refuses an unrelated caller", %{caller: caller, f: f} do
    stranger = AccountsFixtures.user_fixture(%{role: "member"}) |> Access.scope()
    {:ok, _} = Efficiency.enqueue(caller, f.project.id)
    assert {:error, :forbidden} = Efficiency.coverage(stranger, f.project.id)

    assert {:error, :forbidden} =
             Efficiency.configure_schedule(stranger, f.project.id, enabled: true)

    assert {:ok, %{scans: [_], schedule: nil, can_manage: true}} =
             Efficiency.coverage(caller, f.project.id)
  end

  test "a project administrator manages detection without any people grant", %{f: f} do
    user = AccountsFixtures.user_fixture(%{role: "member"})

    grant =
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: f.project.id,
        role: "project_admin",
        people_read: false
      })

    caller = Access.scope(user)
    source = SettingsFixtures.preserve_cached_settings(["insights.min_group_size"])
    {:ok, _} = Settings.put("insights.min_group_size", 10, nil, source)

    assert {:ok, %{can_manage: true, detection: :on, progress_visible: false, scans: []}} =
             Efficiency.coverage(caller, f.project.id)

    assert {:ok, %{enabled: true}} =
             Efficiency.configure_schedule(caller, f.project.id, enabled: true)

    # Removing the person who turned it on changes nothing about the scan.
    Repo.delete!(grant)
    scan = Repo.one!(replay_scans())
    assert :ok = Scans.perform(scan.id, 0)
    assert Repo.aggregate(Finding, :count) == 1

    assert {:error, :forbidden} =
             Efficiency.configure_schedule(caller, f.project.id,
               enabled: false,
               expected_revision: 1
             )

    assert {:error, :forbidden} = Efficiency.enqueue(caller, f.project.id)
  end

  test "a stale sign-in can see detection's state but not change it or ask for a scan", %{f: f} do
    user = AccountsFixtures.user_fixture(%{role: "member"})

    Repo.insert!(%AccessGrant{
      user_id: user.id,
      project_id: f.project.id,
      role: "project_admin",
      people_read: true
    })

    unassured = Access.scope(%{id: user.id})
    assert {:ok, %{can_manage: false}} = Efficiency.coverage(unassured, f.project.id)

    assert {:error, :forbidden} =
             Efficiency.configure_schedule(unassured, f.project.id, enabled: true)

    assert {:error, :forbidden} = Efficiency.enqueue(unassured, f.project.id)
    assert {:error, :forbidden} = Efficiency.analyze(unassured, f.project.id)
    assert Repo.aggregate(Schedule, :count) == 0
  end

  test "nightly refresh does not replace unfinished hourly backlog and config is pinned", %{
    caller: caller,
    f: f
  } do
    {:ok, _} = Efficiency.configure_schedule(caller, f.project.id, enabled: true)
    incremental = Repo.one!(replay_scans())
    assert incremental.options["min_result_bytes"] == 16_384
    assert incremental.options["min_input_requests"] == 4
    assert incremental.options["request_limit"] == 500
    Dispatch.run("refresh")
    Dispatch.run("incremental")
    assert Repo.aggregate(replay_scans(), :count) == 1
    assert Repo.get!(Scan, incremental.id).revision == 0
    assert Repo.get!(Scan, incremental.id).window_end == incremental.window_end
    changed = Map.put(incremental.options, "method_version", "old-method")
    Repo.update!(Ecto.Changeset.change(incremental, options: changed))
    assert {:discard, :method_changed} = Scans.perform(incremental.id, 0)
    assert Repo.get!(Scan, incremental.id).status == "blocked"
    Dispatch.run("incremental")
    assert Repo.aggregate(replay_scans(), :count) == 2
  end

  test "expired checkpoints are suppressed and physically collected", %{caller: caller, f: f} do
    {:ok, job} = Efficiency.enqueue(caller, f.project.id)
    scan = Repo.get!(Scan, job.args["scan_id"])
    expired = DateTime.add(DateTime.utc_now(), -31, :day)
    Repo.update!(Ecto.Changeset.change(scan, window_end: expired))
    assert {:ok, %{scans: []}} = Efficiency.coverage(caller, f.project.id)
    assert Retention.sweep() == 1
    refute Repo.get(Scan, scan.id)
    assert {:discard, :forbidden} = Worker.perform(job)
  end

  test "retention continues beyond a full bounded batch", %{caller: caller, f: f} do
    {:ok, job} = Efficiency.enqueue(caller, f.project.id)
    scan = Repo.get!(Scan, job.args["scan_id"])
    old = DateTime.add(DateTime.utc_now(), -31, :day)

    rows =
      for _ <- 1..101,
          do: %{
            id: Ecto.UUID.generate(),
            project_id: f.project.id,
            actor: %{},
            options: %{},
            coverage: %{},
            mode: "manual",
            status: "complete",
            window_start: DateTime.add(old, -30, :day),
            window_end: old,
            selection_start: DateTime.add(old, -30, :day),
            inserted_at: old,
            updated_at: old
          }

    Repo.insert_all(Scan, rows)
    assert {:snooze, 5} = RetentionWorker.perform(%Oban.Job{})
    assert Repo.aggregate(replay_scans(), :count) == 2
    assert :ok = RetentionWorker.perform(%Oban.Job{})
    assert Repo.aggregate(replay_scans(), :count) == 1
    assert Repo.get!(Scan, scan.id)
  end

  defp finish_all do
    for scan <- Repo.all(from s in Scan, where: s.status in ["pending", "running"]),
        do: finish(scan.id)
  end

  defp finish(id, remaining \\ 20)
  defp finish(_id, 0), do: flunk("scan failed to finish within bounded fixture pages")

  defp finish(id, remaining) do
    scan = Repo.get!(Scan, id)

    if scan.status != "complete" do
      assert :ok = Scans.perform(id, scan.revision)
      finish(id, remaining - 1)
    end
  end
end
