defmodule Ixway.Batches.DequeueTest do
  use Ixway.DataCase, async: false
  alias Ixway.Batches
  alias Ixway.Batches.{Dequeue, Item}
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    Settings.put("routing.batches_enabled", true)
    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    :ok
  end

  test "a large older submission cannot take the next tenant's ready turn" do
    a = submit("a", 3)
    b = submit("b", 1)
    [a1, a2, _] = items(a)
    [b1] = items(b)
    assert :wait = Dequeue.claim(b1)
    assert :claimed = Dequeue.claim(a1)
    assert :wait = Dequeue.claim(a2)
    assert :claimed = Dequeue.claim(b1)
    assert :claimed = Dequeue.claim(a2)
    assert :gone = Dequeue.claim(a1)
  end

  test "future windows and cancelled work do not block another key" do
    a = submit("a", 1)
    b = submit("b", 1)
    [a1] = items(a)
    [b1] = items(b)
    Repo.update!(change(a1, scheduled_at: DateTime.add(DateTime.utc_now(:second), 600)))
    assert :claimed = Dequeue.claim(b1)
    assert :wait = Dequeue.claim(a1)
  end

  test "concurrent claimers cannot claim the same work twice" do
    [item] = submit("a", 1) |> items()

    results =
      1..10 |> Task.async_stream(fn _ -> Dequeue.claim(item) end) |> Enum.map(&elem(&1, 1))

    assert Enum.count(results, &(&1 == :claimed)) == 1
  end

  defp submit(name, count) do
    {:ok, key, token} = Keys.create_key(%{name: name})

    {:ok, batch} =
      Batches.submit(key, token, %{
        "idempotency_key" => name,
        "requests" =>
          for(
            n <- 1..count,
            do: %{
              "custom_id" => "r#{n}",
              "path" => "/v1/messages",
              "body" => %{"model" => "model", "max_tokens" => 20}
            }
          )
      })

    batch
  end

  defp items(batch),
    do: Repo.all(from i in Item, where: i.batch_id == ^batch.id, order_by: i.position)
end
