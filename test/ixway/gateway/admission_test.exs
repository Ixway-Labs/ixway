defmodule Ixway.Gateway.AdmissionTest do
  # Drives the app-started Admission singleton and its named ETS table, and
  # overrides its limits via the application env — cannot run async.
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Admission
  alias Ixway.Observe.Progress

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway.Admission, [])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway.Admission, original)
      drain(Admission)
    end)

    %{original: original}
  end

  # Flush the caller's asynchronous casts. Monitor signals from a different
  # process have their own ordering and need a transition-specific wait.
  defp drain(server) do
    _ = :sys.get_state(server)
    _ = :sys.get_state(server)
    :ok
  end

  test "enter and leave are balanced" do
    base = Admission.in_flight()

    assert :ok = Admission.enter()
    assert Admission.in_flight() == base + 1

    Admission.leave()
    drain(Admission)
    assert Admission.in_flight() == base
  end

  test "sheds :node_saturated above the in-flight ceiling without leaking the slot" do
    base = Admission.in_flight()
    Application.put_env(:ixway, Ixway.Gateway.Admission, max_in_flight: base)

    assert {:shed, :node_saturated} = Admission.enter()
    # The refused request's provisional bump must be released, or the valve
    # ratchets shut.
    assert Admission.in_flight() == base
  end

  test "sheds :observe_backlog when the pipeline is behind" do
    Application.put_env(:ixway, Ixway.Gateway.Admission, max_observe_pending: 0)

    # Enough accepts to make pending positive even when earlier tests left
    # settled ahead of accepted (pending floors at zero).
    bumps = max(Progress.settled() - Progress.accepted(), 0) + 1
    for _ <- 1..bumps, do: Progress.accept()
    assert Progress.pending() >= 1

    assert {:shed, :observe_backlog} = Admission.enter()

    # Rebalance so no later sync call has a phantom envelope to wait for.
    Progress.settle(bumps)
  end

  test "a caller that dies without leave/0 is released by its monitor" do
    base = Admission.in_flight()
    parent = self()

    pid =
      spawn(fn ->
        :ok = Admission.enter()
        send(parent, :entered)
      end)

    assert_receive :entered
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

    # Observing the caller's death does not establish that Admission has
    # handled its separate monitor signal, even after read-only system calls.
    Ixway.TestSync.await(Admission, fn -> Admission.in_flight() == base end)
    assert Admission.in_flight() == base
  end
end
