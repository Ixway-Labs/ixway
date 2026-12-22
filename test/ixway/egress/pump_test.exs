defmodule Ixway.Egress.PumpTest do
  use ExUnit.Case, async: true

  alias Ixway.Egress.Pump

  test "a delayed request cancellation cannot cut a later request on the same process" do
    old = make_ref()
    current = make_ref()
    Pump.with_scope(old, fn -> :ok end)
    Pump.cut(self(), old, :authority_revoked)
    pump = Pump.start(fn emit -> emit.(:current_request) end)
    assert {:item, :current_request} = Pump.with_scope(current, fn -> Pump.next(pump, 1_000) end)
    Pump.ack(pump, :halt)
    assert {:done, :halt} = Pump.next(pump, 1_000)
    pump = Pump.start(fn _ -> Process.sleep(:infinity) end)
    Pump.cut(self(), current, :authority_revoked)
    assert {:cut, :authority_revoked} = Pump.with_scope(current, fn -> Pump.next(pump, 1_000) end)
    Pump.stop(pump)
  end

  test "items arrive one at a time and the producer waits for each answer" do
    test = self()

    pump =
      Pump.start(fn emit ->
        for n <- 1..3, reduce: [] do
          answers ->
            send(test, {:emitting, n})
            [emit.(n) | answers]
        end
      end)

    assert {:item, 1} = Pump.next(pump, 1_000)
    # Not answered yet: the producer must not have moved on to item 2.
    refute_received {:emitting, 2}
    Pump.ack(pump, :cont)
    assert {:item, 2} = Pump.next(pump, 1_000)
    Pump.ack(pump, :cont)
    assert {:item, 3} = Pump.next(pump, 1_000)
    Pump.ack(pump, :halt)

    assert {:done, [:halt, :cont, :cont]} = Pump.next(pump, 1_000)
  end

  test "a quiet producer yields :timeout, and the read continues afterwards" do
    test = self()

    pump =
      Pump.start(fn emit ->
        receive do
          :go -> emit.(:late)
        end
      end)

    assert :timeout = Pump.next(pump, 20)
    send(pump.pid, :go)
    assert {:item, :late} = Pump.next(pump, 1_000)
    Pump.ack(pump, :cont)
    assert {:done, :cont} = Pump.next(pump, 1_000)
    refute_received _anything_else
    _ = test
  end

  test "an exception in the producer is raised in the owner, unchanged" do
    pump = Pump.start(fn _emit -> raise ArgumentError, "upstream exploded" end)

    assert_raise ArgumentError, "upstream exploded", fn -> Pump.next(pump, 1_000) end
  end

  test "await_done answers any item still in flight with :halt" do
    pump =
      Pump.start(fn emit ->
        first = emit.(:a)
        second = emit.(:b)
        {first, second}
      end)

    assert {:item, :a} = Pump.next(pump, 1_000)
    Pump.ack(pump, :halt)

    assert {:halt, :halt} = Pump.await_done(pump)
  end

  test "stop kills a blocked producer without taking the owner with it" do
    pump =
      Pump.start(fn emit ->
        emit.(:only)
        Process.sleep(:infinity)
      end)

    ref = Process.monitor(pump.pid)
    assert {:item, :only} = Pump.next(pump, 1_000)

    assert :ok = Pump.stop(pump)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}
    # The owner is alive (this test is running) and its mailbox is clean.
    refute_received {_ref, _kind, _payload}
  end

  test "the producer acts for the owner: callers and logger metadata carry over" do
    Logger.metadata(request_id: "req-pump")

    pump =
      Pump.start(fn emit ->
        emit.({Process.get(:"$callers"), Logger.metadata()[:request_id]})
      end)

    owner = self()
    assert {:item, {[^owner | _], "req-pump"}} = Pump.next(pump, 1_000)
    Pump.ack(pump, :cont)
    assert {:done, :cont} = Pump.next(pump, 1_000)
  end
end
