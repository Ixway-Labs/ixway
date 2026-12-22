defmodule Ixway.ThreadSummary do
  @moduledoc """
  Summarizes hand-seeded explicit threads the way accretion records them.

  Fixtures that build a request's thread by inserting `request_messages`
  rows directly write the explicit form ADR-0144 keeps for the fallback walk
  and for requests accreted before it. Readers take the serving turn, length
  and tail off the request, so a fixture calls this after seeding — the same
  rule the `RecordThreadsByParent` backfill applies to real history: the
  highest-`seq` boundary serves, and the tail is the last row by position.
  """

  alias Ixway.Repo

  @spec refresh!(request_ids :: [Ecto.UUID.t()]) :: :ok
  def refresh!(request_ids) do
    Repo.query!(
      """
      WITH threads AS (
        SELECT rm.gateway_request_id AS id,
               count(*) AS len,
               (array_agg(m.turn_id ORDER BY m.seq DESC) FILTER (WHERE m.turn_boundary))[1] AS serving,
               (array_agg(rm.message_id ORDER BY rm.position DESC))[1] AS tail
        FROM request_messages rm
        JOIN messages m ON m.id = rm.message_id
        WHERE rm.gateway_request_id = ANY($1)
        GROUP BY rm.gateway_request_id
      )
      UPDATE gateway_requests r
      SET thread_len = t.len, serving_turn_id = t.serving, thread_tail_id = t.tail
      FROM threads t
      WHERE r.id = t.id
      """,
      [Enum.map(request_ids, &Ecto.UUID.dump!/1)]
    )

    :ok
  end
end
