defmodule Ixway.Batches.CollectionTest do
  use Ixway.DataCase, async: false
  alias Ixway.Batches
  alias Ixway.Batches.{Batch, Collection, Dequeue, Item, Scheduler}
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    Settings.put("routing.batches_enabled", true)
    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    {:ok, key, token} = Keys.create_key(%{name: "collection-owner"})
    %{key: key, token: token}
  end

  test "collection is explicit, bounded and refuses mixed execution contracts", ctx do
    for queue <- [
          nil,
          %{},
          %{"min_items" => 0, "max_wait_seconds" => 10},
          %{"min_items" => 2, "max_wait_seconds" => 301},
          %{"min_items" => 2, "max_wait_seconds" => 10, "extra" => true}
        ] do
      assert {:error, :invalid_request} = submit(ctx, Ecto.UUID.generate(), %{"queue" => queue})
    end

    assert {:error, :invalid_request} =
             submit(ctx, "native", %{"queue" => policy(), "execution" => %{"mode" => "native"}})

    assert {:error, :invalid_request} =
             submit(ctx, "short", %{"queue" => policy(), "expires_in_seconds" => 1})

    assert {:ok, plain} = submit(ctx, "immediate")
    [item] = items(plain.id)
    assert :claimed = Dequeue.claim(item)
  end

  test "compatible submissions collect, seal together and leave later arrivals in a new cohort",
       ctx do
    assert {:ok, a} = submit(ctx, "a", %{"queue" => policy()})
    [first] = items(a.id)
    assert :wait = Dequeue.claim(first)
    assert {:snooze, _} = Collection.prepare(Repo.get!(Batch, a.id))

    assert {:ok, b} = submit(ctx, "b", %{"queue" => policy()})
    a_row = Repo.get!(Batch, a.id)
    b_row = Repo.get!(Batch, b.id)
    assert a_row.released_at != nil
    assert a_row.released_at == b_row.released_at
    assert :claimed = Dequeue.claim(first)

    assert {:ok, c} = submit(ctx, "c", %{"queue" => policy()})
    assert Repo.get!(Batch, c.id).released_at == nil
    assert {:snooze, _} = Collection.prepare(Repo.get!(Batch, c.id))
  end

  test "different keys, models and constraints never fill a collection", ctx do
    assert {:ok, a} = submit(ctx, "a", %{"queue" => policy()})
    {:ok, key, token} = Keys.create_key(%{name: "another-owner"})
    assert {:ok, _} = submit(%{key: key, token: token}, "b", %{"queue" => policy()})
    assert {:ok, _} = submit(ctx, "c", %{"queue" => policy(), "requests" => [request("other")]})
    constrained = Map.put(request(), "headers", %{"x-ixway-latency-slo-ms" => "2000"})
    assert {:ok, _} = submit(ctx, "d", %{"queue" => policy(), "requests" => [constrained]})
    assert {:snooze, _} = Collection.prepare(Repo.get!(Batch, a.id))
  end

  test "a deadline releases a partial collection and cannot starve another key", ctx do
    assert {:ok, a} = submit(ctx, "a", %{"queue" => policy()})
    [first] = items(a.id)
    {:ok, key, token} = Keys.create_key(%{name: "ready-owner"})
    assert {:ok, b} = submit(%{key: key, token: token}, "b")
    assert :claimed = Dequeue.claim(hd(items(b.id)))
    batch = Repo.get!(Batch, a.id)
    assert :ready = Collection.prepare(batch, batch.collect_until)
    assert Repo.get!(Batch, a.id).released_at != nil
    assert :claimed = Dequeue.claim(first, batch.collect_until)
  end

  test "paused, cancelled and expired submissions cannot fill a cohort", ctx do
    assert {:ok, a} = submit(ctx, "a", %{"queue" => policy()})
    Repo.get!(Batch, a.id) |> change(paused_at: DateTime.utc_now()) |> Repo.update!()
    assert {:ok, b} = submit(ctx, "b", %{"queue" => policy()})
    assert {:snooze, _} = Collection.prepare(Repo.get!(Batch, b.id))
    assert {:snooze, _} = Collection.prepare(Repo.get!(Batch, a.id))
    assert :wait = Dequeue.claim(hd(items(a.id)))
    assert {:ok, _} = Batches.cancel(ctx.key.id, a.id)
    assert {:snooze, _} = Collection.prepare(Repo.get!(Batch, b.id))
  end

  test "operator dispatch releases economic deferral without changing routing", ctx do
    assert {:ok, a} = submit(ctx, "a")
    batch = Repo.get!(Batch, a.id)
    batch |> change(dispatch_now_at: DateTime.utc_now()) |> Repo.update!()
    [item] = items(a.id)
    assert :ready = Scheduler.prepare(item, batch, request())
    assert Repo.get!(Item, item.id).schedule["reason"] == "operator_dispatch_now"
  end

  test "an orphaned job cannot fill a live collection", ctx do
    assert {:ok, a} = submit(ctx, "orphan", %{"queue" => policy()})
    [item] = items(a.id)
    Repo.delete_all(from j in Oban.Job, where: j.id == ^item.job_id)
    assert {:ok, b} = submit(ctx, "live", %{"queue" => policy()})
    assert Repo.get!(Batch, b.id).released_at == nil
    assert {:snooze, _} = Collection.prepare(Repo.get!(Batch, b.id))
  end

  defp submit(ctx, id, extra \\ %{}),
    do:
      Batches.submit(
        ctx.key,
        ctx.token,
        Map.merge(%{"idempotency_key" => id, "requests" => [request()]}, extra)
      )

  defp request(model \\ "local-model"),
    do: %{
      "custom_id" => "r",
      "path" => "/v1/messages",
      "body" => %{"model" => model, "max_tokens" => 20}
    }

  defp policy, do: %{"min_items" => 2, "max_wait_seconds" => 30}
  defp items(id), do: Repo.all(from i in Item, where: i.batch_id == ^id, order_by: i.position)
end
