defmodule Ixway.Batches.QueueTest do
  use Ixway.DataCase, async: false
  alias Ixway.{Access, AccountsFixtures, Batches}
  alias Ixway.Accounts.Scope
  alias Ixway.Batches.{Batch, Dequeue, Item, Queue}
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    Settings.put("routing.batches_enabled", true)
    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    %{scope: Access.deployment_operator()}
  end

  test "projected turns follow the actual key rotation rather than global FIFO", %{scope: scope} do
    a = submit("a", 3)
    b = submit("b", 2)
    {:ok, snapshot} = Queue.snapshot(scope)
    assert Enum.map(snapshot.lanes.ready, & &1.first.key_name) == ["a", "b", "a", "b", "a"]
    assert Enum.map(snapshot.lanes.ready, & &1.turn) == [1, 2, 3, 4, 5]
    assert :wait = Dequeue.claim(hd(items(b.id)))
    assert :claimed = Dequeue.claim(hd(items(a.id)))
    {:ok, snapshot} = Queue.snapshot(scope)
    assert hd(snapshot.lanes.ready).first.key_name == "b"
    assert hd(snapshot.lanes.running).first.key_name == "a"
  end

  test "pause does not preempt running work and run-now clears pending deferral", %{scope: scope} do
    a = submit("a", 2)
    [first, second] = items(a.id)
    assert :claimed = Dequeue.claim(first)
    assert :ok = Queue.command(scope, a.id, :pause)
    assert :wait = Dequeue.claim(second)
    assert Repo.get!(Item, first.id).state == "running"
    {:ok, snapshot} = Queue.snapshot(scope)
    assert hd(snapshot.lanes.paused).first.batch_id == a.id
    assert :ok = Queue.command(scope, a.id, :resume)
    second |> change(scheduled_at: DateTime.add(DateTime.utc_now(:second), 600)) |> Repo.update!()
    assert :ok = Queue.command(scope, a.id, :run_now)
    assert Repo.get!(Batch, a.id).dispatch_now_at != nil
    assert Repo.get!(Item, second.id).scheduled_at == nil
    assert :claimed = Dequeue.claim(second)
    assert {:error, :not_pending} = Queue.command(scope, a.id, :pause)
  end

  test "collection cards expose membership without reading prompts, results or credentials", %{
    scope: scope
  } do
    a = submit("a", 1, %{"queue" => %{"min_items" => 4, "max_wait_seconds" => 30}})
    {:ok, snapshot} = Queue.snapshot(scope)
    [card] = snapshot.lanes.collecting
    assert card.count == 1
    assert card.first.queue_policy["min_items"] == 4
    assert card.deadline == Repo.get!(Batch, a.id).collect_until
    refute inspect(snapshot) =~ "PRIVATE-PROMPT"
    refute Map.has_key?(card.first, :payload)
    refute Map.has_key?(card.first, :credential)
    refute Map.has_key?(card.first, :result)
    assert :ok = Queue.command(scope, a.id, :run_now)
    {:ok, snapshot} = Queue.snapshot(scope)
    assert snapshot.lanes.collecting == []
    assert hd(snapshot.lanes.ready).first.batch_id == a.id
  end

  test "a provider-native group takes one projected turn", %{scope: scope} do
    a = submit("a", 3)

    Repo.get!(Batch, a.id)
    |> change(execution: %{"mode" => "native", "state" => "pending", "backend" => "provider"})
    |> Repo.update!()

    submit("b", 1)
    {:ok, snapshot} = Queue.snapshot(scope)
    assert [%{count: 3, turn: 1}, %{count: 1, turn: 2}] = snapshot.lanes.ready
  end

  test "orphaned and sleeping jobs cannot block another key's ready turn", %{scope: scope} do
    a = submit("a", 2)
    b = submit("b", 1)
    [first, second] = items(a.id)
    Repo.update_all(from(j in Oban.Job, where: j.id == ^first.job_id), set: [state: "discarded"])

    Repo.update_all(from(j in Oban.Job, where: j.id == ^second.job_id),
      set: [state: "scheduled", scheduled_at: DateTime.add(DateTime.utc_now(), 60)]
    )

    assert :claimed = Dequeue.claim(hd(items(b.id)))
    {:ok, snapshot} = Queue.snapshot(scope)
    assert Enum.any?(snapshot.lanes.attention, &(&1.first.batch_id == a.id))
    refute Enum.any?(snapshot.lanes.ready, &(&1.first.batch_id == a.id))
  end

  test "clipped snapshots withhold positions instead of inventing a complete order", %{
    scope: scope
  } do
    a = submit("a", 1)
    [first] = items(a.id)
    now = DateTime.utc_now()

    Repo.insert_all(
      Item,
      for n <- 1..2_000 do
        %{
          id: Ecto.UUID.generate(),
          batch_id: a.id,
          custom_id: "extra-#{n}",
          position: n,
          state: "pending",
          requested_model: "local-model",
          job_id: first.job_id,
          inserted_at: now,
          updated_at: now
        }
      end
    )

    {:ok, snapshot} = Queue.snapshot(scope)
    assert snapshot.clipped
    assert snapshot.item_count == 2_000
    assert Enum.all?(snapshot.lanes.ready, &is_nil(&1.turn))
  end

  test "deleted worker jobs are reconciled without replaying gateway calls", %{scope: scope} do
    a = submit("a", 1)
    [item] = items(a.id)
    Repo.delete_all(from j in Oban.Job, where: j.id == ^item.job_id)
    {:ok, snapshot} = Queue.snapshot(scope)
    assert hd(snapshot.lanes.attention).first.batch_id == a.id
    assert :ok = perform_job(Ixway.Batches.RetentionWorker, %{})

    assert %{state: "interrupted", error: "worker_terminated", payload: nil} =
             Repo.get!(Item, item.id)

    assert %{credential: nil, native_config: nil} = Repo.get!(Batch, a.id)

    # PostgreSQL gives even a no-op UPDATE a new physical row version.
    stored_version = from b in Batch, where: b.id == ^a.id, select: fragment("ctid::text")
    version = Repo.one!(stored_version)
    assert :ok = perform_job(Ixway.Batches.RetentionWorker, %{})
    assert Repo.one!(stored_version) == version
  end

  test "member and stale or forged scopes cannot read or operate the global queue", %{
    scope: scope
  } do
    a = submit("a", 1)
    member = AccountsFixtures.user_fixture(%{role: "member"}) |> Scope.for_user()
    assert {:error, :forbidden} = Queue.snapshot(member)
    assert {:error, :forbidden} = Queue.command(member, a.id, :cancel)

    assert {:error, :forbidden} =
             Queue.command(
               %{member | role: "owner", permissions: scope.permissions},
               a.id,
               :pause
             )

    assert :ok = Queue.command(scope, a.id, :cancel)
    assert Repo.get!(Item, hd(items(a.id)).id).state == "cancelled"
    assert {:error, :forbidden} = Queue.command(scope, "invalid", :pause)
  end

  defp submit(name, count, extra \\ %{}) do
    {:ok, key, token} = Keys.create_key(%{name: name})

    requests =
      for n <- 1..count do
        %{
          "custom_id" => "r#{n}",
          "path" => "/v1/messages",
          "body" => %{
            "model" => "local-model",
            "max_tokens" => 20,
            "messages" => [%{"role" => "user", "content" => "PRIVATE-PROMPT"}]
          }
        }
      end

    {:ok, batch} =
      Batches.submit(
        key,
        token,
        Map.merge(%{"idempotency_key" => name, "requests" => requests}, extra)
      )

    batch
  end

  defp items(id), do: Repo.all(from i in Item, where: i.batch_id == ^id, order_by: i.position)
end
