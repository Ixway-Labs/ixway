defmodule Ixway.Observe.SessionsTimelineLanesTest do
  @moduledoc """
  A session timeline's lanes run main first, then each agent by when it was
  first seen — on the clock.

  The sort key held `first_seen_at` itself, and Erlang compares DateTime
  structs field by field with `microsecond` before `minute`, so inside one
  hour two subagents were ordered by their microseconds, not their start.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Observe.{Agent, Session, Sessions}

  test "subagent lanes follow first_seen_at on the clock" do
    started = ~U[2026-10-07 10:00:00.000000Z]

    session =
      Repo.insert!(%Session{
        id: Ecto.UUID.generate(),
        source: "asserted",
        started_at: started,
        last_seen_at: started
      })

    agent = fn kind, first_seen_at ->
      Repo.insert!(%Agent{
        id: Ecto.UUID.generate(),
        session_id: session.id,
        agent_key: "agent-#{System.unique_integer([:positive])}",
        kind: kind,
        first_seen_at: first_seen_at,
        last_seen_at: first_seen_at
      })
    end

    # Inserted out of order on purpose, and with the earlier subagent's
    # microseconds the larger of the two.
    later = agent.("subagent", ~U[2026-10-07 10:02:00.100000Z])
    main = agent.("main", ~U[2026-10-07 10:00:00.000000Z])
    earlier = agent.("subagent", ~U[2026-10-07 10:01:00.900000Z])

    lanes = Sessions.timeline(session.id).lanes

    assert Enum.map(lanes, & &1.id) == [main.id, earlier.id, later.id]
  end
end
