defmodule Ixway.Gateway.InFlightAnnounceTest do
  @moduledoc """
  A request exists before it settles, and the fleet's lease table is the only
  thing that knows.

  Everything durable leaves through one `Observe.emit/1` when a request
  finishes, so until this, nothing downstream could say a request was
  *happening* — a page painted its first row for a conversation only once the
  response was complete. `InFlight` already held a lease for exactly that
  window; these assert the lease now carries who the request is and that the
  open and the close are announced.

  The close matters as much as the open. A relay process that dies takes the
  envelope with it, so a page waiting only for the settled row would hold a
  pending request open forever.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.InFlight

  setup do
    Ixway.GlobalState.isolate()
    Phoenix.PubSub.subscribe(Ixway.PubSub, InFlight.topic())
    :ok
  end

  defp entry(overrides \\ %{}) do
    Map.merge(
      %{
        request_id: Ecto.UUID.generate(),
        session_id: "cc-session",
        requested_model: "claude-opus-5",
        resolved_model: "claude-opus-5",
        backend_id: "anthropic",
        stream: true,
        started_at: DateTime.utc_now()
      },
      overrides
    )
  end

  test "a checkout announces the request and lists it" do
    request = entry()

    lease = InFlight.checkout("anthropic", request)

    # The announced copy is the caller's entry, unstamped: announcements are
    # node-local, so there is no peer that needs telling whose open this was
    # (remote depth rides `FleetDepth`'s coalesced snapshots instead).
    announced = request

    assert_receive {:request_started, ^announced}, 500
    assert Enum.any?(InFlight.list(), &(&1.request_id == request.request_id))

    InFlight.checkin(lease)

    # The close is the same entry the open carried — in particular the
    # session identity, so a page watching one session can tell whose close
    # this was instead of reloading on every close on the node.
    assert_receive {:request_closed, ^announced}, 500
    refute Enum.any?(InFlight.list(), &(&1.request_id == request.request_id))
  end

  test "the close names its session" do
    request = entry(%{session_id: "the-session-that-owns-this"})

    lease = InFlight.checkout("anthropic", request)
    assert_receive {:request_started, _entry}, 500

    InFlight.checkin(lease)

    assert_receive {:request_closed, closed}, 500
    assert closed.request_id == request.request_id
    assert closed.session_id == "the-session-that-owns-this"
  end

  test "a crashed relay closes its request rather than leaving it open" do
    # The lease leak this server was built to prevent, in its observable form:
    # a pending row nobody will ever clear because no envelope was emitted.
    request = entry()

    owner =
      spawn(fn ->
        InFlight.checkout("anthropic", request)
        receive do: (:never -> :ok)
      end)

    assert_receive {:request_started, _entry}, 500

    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}

    # The monitor path announces the same entry an explicit checkin would —
    # session identity included — because the caller no longer exists to say
    # whose request just vanished.
    assert_receive {:request_closed, closed}, 1_000
    assert closed.request_id == request.request_id
    assert closed.session_id == request.session_id
    assert InFlight.list() == []
  end

  test "a checkout without an entry announces nothing and lists nothing" do
    # Every caller that predates the entry — and the saturation accounting
    # itself, which never cared who a request was.
    lease = InFlight.checkout("anthropic")

    refute_receive {:request_started, _entry}, 200
    assert InFlight.list() == []

    # It still counts toward depth, which is what it was always for.
    assert InFlight.depth("anthropic") == 1

    InFlight.checkin(lease)
    assert InFlight.depth("anthropic") == 0
  end

  test "the lease still measures depth and age with an entry on it" do
    # The entry widened the lease tuple, and two `:ets.match` patterns read it
    # positionally — depth and the wait estimate both went silently to zero
    # when that shape changed.
    first = InFlight.checkout("ollama", entry())
    _second = InFlight.checkout("ollama", entry())

    assert InFlight.depth("ollama") == 2
    assert length(InFlight.elapsed_ms("ollama")) == 2
    assert Enum.all?(InFlight.elapsed_ms("ollama"), &(&1 >= 0))

    InFlight.checkin(first)
    assert InFlight.depth("ollama") == 1
  end

  test "listing is newest first, so a page paints them in the order it reads rows" do
    old = entry(%{started_at: ~U[2026-08-05 10:00:00.000000Z]})
    new = entry(%{started_at: ~U[2026-08-05 10:00:05.000000Z]})

    InFlight.checkout("anthropic", old)
    InFlight.checkout("anthropic", new)

    assert InFlight.list() |> Enum.map(& &1.request_id) == [new.request_id, old.request_id]
  end
end
