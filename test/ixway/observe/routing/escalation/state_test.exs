defmodule Ixway.Observe.Routing.Escalation.StateTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Routing.Escalation.Cache
  alias Ixway.Observe.Routing.Escalation.{Judgment, State}

  @floor ~U[1970-01-01 00:00:00.000000Z]
  @id_floor "00000000-0000-0000-0000-000000000000"

  setup do
    Cache.reset()
    Cache.ready()
    on_exit(&Cache.reset/0)
    :ok
  end

  test "cyclic repair finds a completion behind the update cursor" do
    id = "00000000-0000-4000-8000-000000000001"
    session = "backdated-repair-#{System.unique_integer([:positive])}"
    generation = "generation"
    future = DateTime.add(DateTime.utc_now(), 3_600, :second)

    Repo.insert!(%Judgment{
      id: id,
      request_id: Ecto.UUID.generate(),
      session_id: session,
      intent: "ixway/escalation",
      generation: generation,
      source: "live",
      verdict: "escalate",
      judged_at: DateTime.utc_now(),
      updated_at: DateTime.add(future, -7_200, :second)
    })

    # The update cursor is already ahead, and the cyclic cursor is after every
    # UUID. The first bounded page wraps without finding the late row.
    assert {{^future, "ffffffff-ffff-4fff-bfff-ffffffffffff"}, @id_floor} =
             State.repair(
               {future, "ffffffff-ffff-4fff-bfff-ffffffffffff"},
               "ffffffff-ffff-4fff-bfff-ffffffffffff"
             )

    assert :none = Cache.lookup(session, "ixway/escalation", generation)

    # The next page starts at the beginning and repairs it even though its
    # updated_at remains behind the fast cursor.
    assert {{^future, "ffffffff-ffff-4fff-bfff-ffffffffffff"}, _repair_cursor} =
             State.repair(
               {future, "ffffffff-ffff-4fff-bfff-ffffffffffff"},
               @id_floor
             )

    assert {:ok, %{judgment_id: ^id}} =
             Cache.lookup(session, "ixway/escalation", generation)
  end

  test "empty history establishes readiness and stable cursors" do
    Repo.delete_all(Judgment)

    assert {{@floor, @id_floor}, @id_floor} =
             State.repair({@floor, @id_floor}, @id_floor)

    assert :none = Cache.lookup("missing", "ixway/escalation", "generation")
  end

  test "partial repair cannot certify a restarted cache as warm" do
    Cache.reset()
    State.repair({@floor, @id_floor}, @id_floor)
    refute Cache.warmed?()
    assert :unavailable = Cache.lookup("missing", "ixway/escalation", "generation")
  end
end
