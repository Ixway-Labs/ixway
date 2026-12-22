defmodule Ixway.TestSyncTest do
  use ExUnit.Case, async: true

  alias Ixway.TestSync

  test "already completed work needs no notification" do
    server = start_supervised!({Agent, fn -> :ready end})
    assert :ok = TestSync.await(server, fn -> Agent.get(server, & &1) == :ready end)
  end

  test "a callback wakes a subscribed waiter" do
    server = start_supervised!({Agent, fn -> :waiting end})
    parent = self()

    task =
      Task.async(fn ->
        TestSync.await(server, fn ->
          state = Agent.get(server, & &1)
          send(parent, {:checked, state})
          state == :ready
        end)
      end)

    # The predicate runs after subscription, so this is a real event test,
    # not a race that might only exercise the already-completed fast path.
    assert_receive {:checked, :waiting}
    Agent.update(server, fn _ -> :ready end)
    assert :ok = Task.await(task)
  end

  test "one waiter's cleanup does not remove another waiter's subscription" do
    server = start_supervised!({Agent, fn -> 0 end})
    parent = self()

    [first, second] =
      for target <- [1, 2] do
        Task.async(fn ->
          TestSync.await(server, fn ->
            state = Agent.get(server, & &1)
            send(parent, {:checked, target, state})
            state >= target
          end)
        end)
      end

    assert_receive {:checked, 1, 0}
    assert_receive {:checked, 2, 0}
    Agent.update(server, fn _ -> 1 end)
    assert :ok = Task.await(first)
    assert_receive {:checked, 2, 1}
    Agent.update(server, fn _ -> 2 end)
    assert :ok = Task.await(second)
  end

  test "a timed-out wait fails and removes its subscription" do
    server = start_supervised!({Agent, fn -> :waiting end})

    assert_raise ExUnit.AssertionError, ~r/did not reach the expected state/, fn ->
      TestSync.await(server, fn -> false end, 1)
    end

    Agent.update(server, fn _ -> :ready end)
    :sys.get_state(server)
    refute_received {_reference, :changed}
  end
end
