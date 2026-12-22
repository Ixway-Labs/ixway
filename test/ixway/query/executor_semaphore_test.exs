defmodule Ixway.Query.ExecutorSemaphoreTest do
  use ExUnit.Case, async: false

  alias Ixway.Query.Executor

  @tag :regression
  test "completed queries release their monitors on a long-lived caller" do
    key = {:executor_probe, make_ref()}
    before = monitored_caller_count(self())

    for _ <- 1..100 do
      assert :ok = GenServer.call(Executor, {:acquire, key})
      assert :ok = GenServer.call(Executor, {:release, key})
    end

    assert monitored_caller_count(self()) == before
    refute :ets.member(Executor, key)
  end

  @tag :regression
  test "an old released caller exiting cannot clear the current caller's slot" do
    key = {:executor_probe, make_ref()}
    parent = self()

    old =
      spawn(fn ->
        :ok = GenServer.call(Executor, {:acquire, key})
        :ok = GenServer.call(Executor, {:release, key})
        send(parent, :old_released)
        receive do: (:finish -> :ok)
      end)

    assert_receive :old_released

    current =
      spawn(fn ->
        :ok = GenServer.call(Executor, {:acquire, key})
        send(parent, :current_acquired)

        receive do
          :finish -> GenServer.call(Executor, {:release, key})
        end
      end)

    on_exit(fn ->
      for pid <- [old, current], Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    assert_receive :current_acquired
    ref = Process.monitor(old)
    send(old, :finish)
    assert_receive {:DOWN, ^ref, :process, ^old, :normal}
    eventually(fn -> monitored_caller_count(old) == 0 end)
    assert :busy = GenServer.call(Executor, {:acquire, key})
    assert :ets.member(Executor, key)
    send(current, :finish)
    eventually(fn -> not :ets.member(Executor, key) end)
  end

  test "busy attempts and a non-owner release preserve the owner without leaking monitors" do
    key = {:executor_probe, make_ref()}
    parent = self()

    owner =
      spawn(fn ->
        :ok = GenServer.call(Executor, {:acquire, key})
        send(parent, :owner_acquired)
        receive do: (:finish -> :ok)
      end)

    on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)
    assert_receive :owner_acquired
    before = monitored_caller_count(self())

    for _ <- 1..100 do
      assert :busy = GenServer.call(Executor, {:acquire, key})
      assert :ok = GenServer.call(Executor, {:release, key})
    end

    assert monitored_caller_count(self()) == before
    assert :busy = GenServer.call(Executor, {:acquire, key})
    ref = Process.monitor(owner)
    send(owner, :finish)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}
    eventually(fn -> not :ets.member(Executor, key) end)
  end

  defp monitored_caller_count(pid) do
    {:monitors, monitors} = Process.info(Process.whereis(Executor), :monitors)
    Enum.count(monitors, &(&1 == {:process, pid}))
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: assert(check.())

  defp eventually(check, attempts) do
    if check.(),
      do: :ok,
      else:
        (
          Process.sleep(10)
          eventually(check, attempts - 1)
        )
  end
end
