defmodule Ixway.Gateway.InFlightTest do
  @moduledoc """
  The counter that decides whether a backend is saturated, and therefore
  whether traffic gets diverted away from it.

  The failure worth testing hardest is not miscounting by one — it is a lease
  that never returns. Saturation triggers diversion, so a single leaked lease
  against a serialized backend permanently reroutes every request away from
  perfectly healthy hardware, quietly, forever. Ollama exposes no metrics to
  contradict us, so nothing else would notice.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.InFlight

  setup do
    Ixway.GlobalState.isolate()
    :ok
  end

  test "depth rises and falls with leases" do
    assert InFlight.depth("b") == 0

    a = InFlight.checkout("b")
    assert InFlight.depth("b") == 1

    b = InFlight.checkout("b")
    assert InFlight.depth("b") == 2

    InFlight.checkin(a)
    assert InFlight.depth("b") == 1

    InFlight.checkin(b)
    assert InFlight.depth("b") == 0
  end

  test "backends are counted independently" do
    InFlight.checkout("local")
    InFlight.checkout("local")
    InFlight.checkout("cloud")

    assert InFlight.depth("local") == 2
    assert InFlight.depth("cloud") == 1
  end

  test "known output bounds do not make missing or invalid input work complete" do
    for input <- [nil, -1, "100"] do
      lease =
        InFlight.checkout(
          "work-bounds",
          Map.merge(entry("missing-input"), %{
            input_tokens: input,
            max_output_tokens: 50
          })
        )

      refute InFlight.work_summary("work-bounds")["complete"]
      assert InFlight.work_summary("work-bounds")["input_tokens"] == 0
      assert InFlight.work_summary("work-bounds")["output_token_bound"] == 50
      InFlight.checkin(lease)
    end

    empty =
      InFlight.checkout(
        "work-bounds",
        Map.merge(entry("empty-input"), %{
          input_tokens: 0,
          max_output_tokens: 50
        })
      )

    assert InFlight.work_summary("work-bounds")["complete"]
    InFlight.checkin(empty)
  end

  test "a crashed owner releases its leases" do
    # The leak that matters: a client disconnect takes the request process with
    # it, mid-relay, without an explicit checkin.
    Phoenix.PubSub.subscribe(Ixway.PubSub, InFlight.topic())
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        InFlight.checkout("b", entry("first"))
        InFlight.checkout("b", entry("second"))
        send(parent, :leases_checked_out)
        receive do: (:never -> :ok)
      end)

    assert_receive :leases_checked_out
    assert InFlight.depth("b") == 2

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert_receive {:request_closed, %{request_id: "first"}}
    assert_receive {:request_closed, %{request_id: "second"}}
    assert InFlight.depth("b") == 0
  end

  test "elapsed ages are kept per backend, not per node" do
    # The reader is the routing loop, per candidate per request, so the read
    # must be O(this backend's leases): a busy neighbor's leases must neither
    # appear in the answer nor be the price of computing it.
    first = InFlight.checkout("a")
    _second = InFlight.checkout("a")
    _other = InFlight.checkout("b")

    assert length(InFlight.elapsed_ms("a")) == 2
    assert length(InFlight.elapsed_ms("b")) == 1
    assert InFlight.elapsed_ms("idle") == []
    assert Enum.all?(InFlight.elapsed_ms("a"), &(&1 >= 0))

    InFlight.checkin(first)

    assert length(InFlight.elapsed_ms("a")) == 1
    assert length(InFlight.elapsed_ms("b")) == 1
  end

  test "a double checkin releases depth and age exactly once" do
    lease = InFlight.checkout("b")
    _held = InFlight.checkout("b")

    InFlight.checkin(lease)
    InFlight.checkin(lease)

    assert InFlight.depth("b") == 1
    assert length(InFlight.elapsed_ms("b")) == 1
  end

  test "a crashed owner releases its ages along with its depth" do
    # Synchronized on the close announcement rather than by polling: the
    # server broadcasts the close only after it has released the lease on the
    # :DOWN, so receiving it proves the cleanup ran.
    Phoenix.PubSub.subscribe(Ixway.PubSub, InFlight.topic())

    entry = %{
      request_id: "req-crashed-owner",
      session_id: nil,
      requested_model: nil,
      resolved_model: nil,
      backend_id: "b",
      stream: false,
      started_at: DateTime.utc_now()
    }

    survivor = InFlight.checkout("b")

    owner =
      spawn(fn ->
        InFlight.checkout("b", entry)
        receive do: (:never -> :ok)
      end)

    ref = Process.monitor(owner)
    assert_receive {:request_started, _entry}, 500
    assert InFlight.depth("b") == 2
    assert length(InFlight.elapsed_ms("b")) == 2

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    assert_receive {:request_closed, %{request_id: "req-crashed-owner"}}, 1_000

    # Only the dead owner's lease went — the survivor still counts and ages.
    assert InFlight.depth("b") == 1
    assert length(InFlight.elapsed_ms("b")) == 1

    InFlight.checkin(survivor)
    assert InFlight.depth("b") == 0
    assert InFlight.elapsed_ms("b") == []
  end

  test "checking in twice does not drive the counter negative" do
    # The monitor and an explicit checkin can both fire for the same lease. A
    # negative counter would read as capacity available forever — the mirror
    # image of the leak, and just as invisible.
    lease = InFlight.checkout("b")

    InFlight.checkin(lease)
    InFlight.checkin(lease)

    assert InFlight.depth("b") == 0
  end

  test "input tokens in flight are kept per backend and released exactly" do
    # Read per candidate per request, so it is a running aggregate rather than
    # a walk over the backend's leases — which makes the release arithmetic
    # the thing to get right. A lease with no estimate must subtract nothing:
    # a "floor at zero" applied to a zero decrement would clobber every other
    # lease's tokens on the backend.
    small = InFlight.checkout("b", entry("small", 100))
    large = InFlight.checkout("b", entry("large", 250))
    unestimated = InFlight.checkout("b", entry("unestimated", nil))
    bare = InFlight.checkout("b")
    _neighbour = InFlight.checkout("c", entry("neighbour", 7))

    assert InFlight.input_tokens("b") == 350
    assert InFlight.input_tokens("c") == 7
    assert InFlight.input_tokens("idle") == 0

    InFlight.checkin(unestimated)
    InFlight.checkin(bare)
    assert InFlight.input_tokens("b") == 350

    InFlight.checkin(large)
    InFlight.checkin(large)
    assert InFlight.input_tokens("b") == 100

    InFlight.checkin(small)
    assert InFlight.input_tokens("b") == 0
    assert InFlight.input_tokens("c") == 7
  end

  test "a crashed owner releases its input tokens with its depth" do
    Phoenix.PubSub.subscribe(Ixway.PubSub, InFlight.topic())
    survivor = InFlight.checkout("b", entry("survivor", 40))

    owner =
      spawn(fn ->
        InFlight.checkout("b", entry("doomed", 500))
        receive do: (:never -> :ok)
      end)

    ref = Process.monitor(owner)
    assert_receive {:request_started, %{request_id: "doomed"}}, 500
    assert InFlight.input_tokens("b") == 540

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    assert_receive {:request_closed, %{request_id: "doomed"}}, 1_000

    assert InFlight.input_tokens("b") == 40
    InFlight.checkin(survivor)
    assert InFlight.input_tokens("b") == 0
  end

  test "a backend's leases are read without touching a deep neighbour's" do
    # The per-backend index is range-keyed, so a small local backend's ages
    # come back exactly while a cloud neighbour holds thousands of leases.
    for _ <- 1..2_000, do: InFlight.checkout("deep")
    InFlight.checkout("shallow")
    InFlight.checkout("shallow")

    assert length(InFlight.elapsed_ms("shallow")) == 2
    assert length(InFlight.elapsed_ms("deep")) == 2_000
    assert InFlight.depths() == %{"deep" => 2_000, "shallow" => 2}
  end

  test "checking in an unknown lease is harmless" do
    assert InFlight.checkin(make_ref()) == :ok
    assert InFlight.checkin(nil) == :ok
    assert InFlight.depth("b") == 0
  end

  test "the request path survives the accounting being down" do
    # Boot ordering, a crash, a release swap. The relay is the product and
    # saturation accounting is an optimization, so losing the counters must
    # degrade the signal rather than fail requests that would otherwise be
    # served — the same rule that made Finch's pool-exhaustion raise a bug.
    :ok = Supervisor.terminate_child(Ixway.Supervisor, InFlight)

    assert InFlight.unavailable?()
    assert InFlight.checkout("b") == nil
    assert InFlight.depth("b") == 0
    assert InFlight.checkin(nil) == :ok

    {:ok, _pid} = Supervisor.restart_child(Ixway.Supervisor, InFlight)

    refute InFlight.unavailable?()
    assert is_reference(InFlight.checkout("b"))
  end

  defp entry(request_id, input_tokens \\ nil) do
    %{
      request_id: request_id,
      session_id: nil,
      requested_model: nil,
      resolved_model: nil,
      backend_id: "b",
      stream: false,
      input_tokens: input_tokens,
      started_at: DateTime.utc_now()
    }
  end
end
