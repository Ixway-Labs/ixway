defmodule Ixway.Operator.BatchQueueSettingsTest do
  use Ixway.DataCase, async: false

  alias Ixway.Operator.{ConfiguredOban, Settings, SettingsCache}

  test "boot restores the stored limit without losing queue options or enabling disabled queues" do
    original = Application.get_env(:ixway, Oban)
    queues = [inference_batch: [limit: 4, paused: true, dispatch_cooldown: 25]]
    Application.put_env(:ixway, Oban, Keyword.put(original, :queues, queues))

    on_exit(fn ->
      Application.put_env(:ixway, Oban, original)
      SettingsCache.delete("jobs.inference_batch_concurrency")
    end)

    assert Settings.value!("jobs.inference_batch_concurrency") == 4
    assert {:ok, _} = Settings.put("jobs.inference_batch_concurrency", 3)

    assert ConfiguredOban.queues(queues)[:inference_batch] ==
             [limit: 3, paused: true, dispatch_cooldown: 25]

    # A stored limit scales a queue this node runs; it never starts one the
    # node's configuration left out, and a default limit used to add it back.
    assert Keyword.keys(ConfiguredOban.queues(queues)) == [:inference_batch]

    assert ConfiguredOban.queues(false) == false
  end

  test "a stored batch-worker limit scales a running local queue without resuming it" do
    assert Oban.check_queue(queue: :inference_batch) == nil

    on_exit(fn ->
      SettingsCache.delete("jobs.inference_batch_concurrency")

      if Oban.check_queue(queue: :inference_batch) do
        Oban.stop_queue(queue: :inference_batch, local_only: true)
        await_queue(Oban.Queues, &is_nil/1)
      end
    end)

    assert :ok =
             Oban.start_queue(queue: :inference_batch, limit: 2, paused: true, local_only: true)

    await_queue(Oban.Queues, &match?(%{limit: 2, paused: true}, &1))
    assert {:ok, _} = Settings.put("jobs.inference_batch_concurrency", 3)
    await_queue({:producer, "inference_batch"}, &match?(%{limit: 3, paused: true}, &1))
    assert {:ok, _} = Settings.reset("jobs.inference_batch_concurrency")
    await_queue({:producer, "inference_batch"}, &match?(%{limit: 2, paused: true}, &1))
  end

  defp await_queue(role, predicate) do
    server = Oban.Registry.whereis(Oban, role)
    Ixway.TestSync.await(server, fn -> predicate.(Oban.check_queue(queue: :inference_batch)) end)
  end
end
