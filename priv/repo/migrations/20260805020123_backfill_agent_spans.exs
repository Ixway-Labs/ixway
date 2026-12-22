defmodule Ixway.Repo.Migrations.BackfillAgentSpans do
  use Ecto.Migration

  # `agents.first_seen_at`/`last_seen_at` were both stamped when the row was
  # minted and never touched again — `Accretion.ensure_agent/1` returned the
  # existing row untouched on every request after the first. Every agent in
  # every database therefore reports a span of exactly zero.
  #
  # `Accretion.touch_agent/2` fixes it going forward. This repairs what is
  # already stored, from the requests themselves, which is where the truth was
  # all along.
  #
  # Not a re-derivation: it reads `gateway_requests.derived_agent_id`, which
  # accretion already wrote correctly. An agent with no requests attributed to
  # it keeps what it has — there is nothing to compute from, and a zero span is
  # not worse than an invented one.

  def up do
    execute("""
    UPDATE agents a
    SET first_seen_at = s.started,
        last_seen_at = s.ended,
        updated_at = now()
    FROM (
      SELECT derived_agent_id AS id,
             min(requested_at) AS started,
             max(coalesce(completed_at, requested_at)) AS ended
      FROM gateway_requests
      WHERE derived_agent_id IS NOT NULL
      GROUP BY derived_agent_id
    ) s
    WHERE a.id = s.id
      AND (a.first_seen_at <> s.started OR a.last_seen_at <> s.ended)
    """)
  end

  # Irreversible on purpose. The previous values are not a state worth
  # restoring — they were `first_seen_at` written twice — and re-deriving would
  # produce these same numbers again.
  def down, do: :ok
end
