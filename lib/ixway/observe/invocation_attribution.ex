defmodule Ixway.Observe.InvocationAttribution do
  @moduledoc """
  Which skill, workflow or agent type each tool call ran under (ADR-0289,
  decision 6). Derived after accretion from `Ixway.Observe.Invocations`'
  stored activations, idempotently, beside `Ixway.Observe.ToolCalls.link_spawns/1`.

  Writes `tool_calls.attributed_kind`, `attributed_name`, `attributed_source`
  and `attributed_confidence`. NULL means the call ran under no recognized
  activation; it is never spread across skills.

  ## Within one agent, per turn

  Activations in a turn are ordered by (message `seq`, block position):

  1. A call whose own `invoked_kind` is `skill` or `workflow` is an activation
     at its use block.
  2. A message holding a `skill_body` block (the skill text the harness
     injects) is an activation at (seq, -1), kind `skill`. Its name is, in
     order, the `command` marker in the same message (which keeps a plugin
     namespace such as `plugin:skill`), the name of a `skill` call whose
     result is this message, then the `skill_body` directory name.

  Rule 2 exists because Claude Code delivers a model-invoked skill's text in
  the user message after the `Skill` call's result, and that message holds a
  non-tool-result block, so it opens a *new* turn. "Same turn as the Skill
  call" would therefore never reach the calls the skill drove. Treating the
  skill-text message as an activation of the turn it opens attributes them,
  and the next message that opens a turn still ends the activation. A typed
  slash command puts `command` and `skill_body` in the opening message itself.

  Each call whose use message is in the turn gets:

  * its own `skill`/`workflow` activation: `self`, `high`;
  * else the latest activation strictly before it: `turn`, `medium`;
  * else NULL. (A `spawn` value is left alone then: inheritance owns it.)

  An `Agent` call typed `agent_type` is an ordinary call here. Calls with no
  use message yet are untouched.

  ## Across spawn edges, per session

  A call in a subagent whose source is NULL or `spawn` takes its spawning
  call's value: `agent_type` from a typed spawn call, else the spawning
  call's own attribution, as `spawn`, with confidence the lesser of that
  value's and the edge's (`verified` high, `inferred` medium, otherwise low).
  It repeats for nested subagents, at most eight passes. A subagent's own
  in-turn activation always wins.

  Both passes write only rows whose values differ, so a re-run writes nothing.
  """

  alias Ixway.Repo

  @kinds ~w(skill workflow agent_type)
  @sources ~w(self turn spawn)
  @confidences ~w(high medium low)

  @doc "The kinds a call can run under, for a filter's options."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  How an attribution was decided: `self` (the call is the activation),
  `turn` (it follows an activation in the same turn of the same agent) or
  `spawn` (its agent was spawned under it).
  """
  @spec sources() :: [String.t()]
  def sources, do: @sources

  @doc "How strong an attribution's evidence is."
  @spec confidences() :: [String.t()]
  def confidences, do: @confidences

  @max_passes 8

  # The activation ladder over a set of messages (`scope`). `scope` is a
  # CTE the caller supplies; everything below is shared. `activations` is
  # MATERIALIZED so the per-call lookup scans its few rows rather than
  # re-deriving them from every message of a long turn.
  @attribute_sql """
  , calls AS (
    SELECT tc.id, tc.invoked_kind, tc.invoked_name, s.turn_id, s.seq,
           COALESCE((SELECT min(mb.position) FROM message_blocks mb
                      WHERE mb.message_id = s.id AND mb.block_hash = tc.use_block_hash), 0) AS pos
      FROM scope s JOIN tool_calls tc ON tc.use_message_id = s.id
  ),
  activations AS MATERIALIZED (
    SELECT c.turn_id, c.seq, c.pos, c.invoked_kind AS kind, c.invoked_name AS name
      FROM calls c
     WHERE c.invoked_kind IN ('skill', 'workflow') AND c.turn_id IS NOT NULL
    UNION ALL
    SELECT s.turn_id, s.seq, -1, 'skill',
           COALESCE(
             (SELECT cb.invoked_name FROM message_blocks mb
                JOIN content_blocks cb ON cb.hash = mb.block_hash
               WHERE mb.message_id = s.id AND cb.invoked_kind = 'command'
               ORDER BY mb.position LIMIT 1),
             (SELECT tc.invoked_name FROM tool_calls tc
               WHERE tc.result_message_id = s.id AND tc.invoked_kind = 'skill'
               ORDER BY tc.inserted_at, tc.id LIMIT 1),
             (SELECT cb.invoked_name FROM message_blocks mb
                JOIN content_blocks cb ON cb.hash = mb.block_hash
               WHERE mb.message_id = s.id AND cb.invoked_kind = 'skill_body'
               ORDER BY mb.position LIMIT 1))
      FROM scope s
     WHERE s.turn_id IS NOT NULL
       AND EXISTS (SELECT 1 FROM message_blocks mb
                     JOIN content_blocks cb ON cb.hash = mb.block_hash
                    WHERE mb.message_id = s.id AND cb.invoked_kind = 'skill_body')
  ),
  computed AS (
    SELECT c.id,
           CASE WHEN c.invoked_kind IN ('skill', 'workflow') THEN c.invoked_kind ELSE a.kind END AS kind,
           CASE WHEN c.invoked_kind IN ('skill', 'workflow') THEN c.invoked_name ELSE a.name END AS name,
           CASE WHEN c.invoked_kind IN ('skill', 'workflow') THEN 'self'
                WHEN a.kind IS NOT NULL THEN 'turn' END AS source,
           CASE WHEN c.invoked_kind IN ('skill', 'workflow') THEN 'high'
                WHEN a.kind IS NOT NULL THEN 'medium' END AS confidence
      FROM calls c
      LEFT JOIN LATERAL (
        SELECT x.kind, x.name FROM activations x
         WHERE x.turn_id = c.turn_id AND (x.seq, x.pos) < (c.seq, c.pos)
         ORDER BY x.seq DESC, x.pos DESC LIMIT 1) a ON true
  )
  UPDATE tool_calls tc
     SET attributed_kind = c.kind, attributed_name = c.name,
         attributed_source = c.source, attributed_confidence = c.confidence
    FROM computed c
   WHERE tc.id = c.id
     AND (tc.attributed_kind, tc.attributed_name, tc.attributed_source, tc.attributed_confidence)
         IS DISTINCT FROM (c.kind, c.name, c.source, c.confidence)
     AND NOT (c.source IS NULL AND tc.attributed_source = 'spawn')
  """

  @turns_scope """
  WITH scope AS (
    SELECT m.id, m.turn_id, m.seq FROM messages m
     WHERE m.agent_id = $1 AND m.turn_id = ANY($2::uuid[])
  )
  """

  @session_scope """
  WITH scope AS (
    SELECT m.id, m.turn_id, m.seq FROM messages m
      JOIN agents a ON a.id = m.agent_id
     WHERE a.session_id = $1
  )
  """

  @turns_sql @turns_scope <> @attribute_sql
  @session_sql @session_scope <> @attribute_sql

  @inherit_sql """
  WITH edges AS (
    SELECT a.id AS agent_id, a.spawn_confidence, sc.invoked_kind, sc.invoked_name,
           sc.attributed_kind, sc.attributed_name, sc.attributed_confidence
      FROM agents a
      JOIN LATERAL (
        SELECT s.invoked_kind, s.invoked_name, s.attributed_kind, s.attributed_name,
               s.attributed_confidence
          FROM tool_calls s
         WHERE s.session_id = a.session_id AND s.tool_use_id = a.spawning_tool_use_id
         ORDER BY s.inserted_at, s.id LIMIT 1) sc ON true
     WHERE a.session_id = $1 AND a.spawning_tool_use_id IS NOT NULL
  ),
  ranked AS (
    SELECT e.*,
           CASE e.spawn_confidence WHEN 'verified' THEN 3 WHEN 'inferred' THEN 2 ELSE 1 END AS edge_rank,
           CASE e.attributed_confidence WHEN 'high' THEN 3 WHEN 'medium' THEN 2 ELSE 1 END AS own_rank
      FROM edges e
  ),
  computed AS (
    SELECT r.agent_id,
           CASE WHEN r.invoked_kind = 'agent_type' THEN 'agent_type' ELSE r.attributed_kind END AS kind,
           CASE WHEN r.invoked_kind = 'agent_type' THEN r.invoked_name ELSE r.attributed_name END AS name,
           CASE WHEN r.invoked_kind = 'agent_type' OR r.attributed_kind IS NOT NULL THEN 'spawn' END AS source,
           CASE WHEN r.invoked_kind = 'agent_type' THEN
                  CASE r.edge_rank WHEN 3 THEN 'high' WHEN 2 THEN 'medium' ELSE 'low' END
                WHEN r.attributed_kind IS NOT NULL THEN
                  CASE least(r.edge_rank, r.own_rank) WHEN 3 THEN 'high' WHEN 2 THEN 'medium' ELSE 'low' END
           END AS confidence
      FROM ranked r
  )
  UPDATE tool_calls tc
     SET attributed_kind = c.kind, attributed_name = c.name,
         attributed_source = c.source, attributed_confidence = c.confidence
    FROM computed c
   WHERE tc.agent_id = c.agent_id
     AND (tc.attributed_source IS NULL OR tc.attributed_source = 'spawn')
     AND (tc.attributed_kind, tc.attributed_name, tc.attributed_source, tc.attributed_confidence)
         IS DISTINCT FROM (c.kind, c.name, c.source, c.confidence)
  """

  @doc """
  Attributes the calls used in the given turns of one agent (the within-agent
  pass). Returns how many rows changed. Turn ids are those of
  `messages.turn_id`; nil entries are ignored.
  """
  @spec attribute_turns(agent_id :: Ecto.UUID.t(), turn_ids :: [Ecto.UUID.t() | nil]) ::
          non_neg_integer()
  def attribute_turns(agent_id, turn_ids) do
    case turn_ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        0

      ids ->
        Repo.query!(@turns_sql, [
          Ecto.UUID.dump!(agent_id),
          Enum.map(ids, &Ecto.UUID.dump!/1)
        ]).num_rows
    end
  end

  @doc """
  Carries attribution across spawn edges for one session, repeating for
  nested subagents until nothing changes. Returns how many rows changed.
  """
  @spec inherit(session_id :: Ecto.UUID.t()) :: non_neg_integer()
  def inherit(session_id), do: inherit(Ecto.UUID.dump!(session_id), @max_passes, 0)

  defp inherit(_session, 0, total), do: total

  defp inherit(session, passes, total) do
    case Repo.query!(@inherit_sql, [session]).num_rows do
      0 -> total
      n -> inherit(session, passes - 1, total + n)
    end
  end

  @doc """
  Recomputes every turn of every agent in a session, then inheritance. For
  backfill and tests; per-request derivation uses `attribute_turns/2`.
  """
  @spec recompute_session(session_id :: Ecto.UUID.t()) :: non_neg_integer()
  def recompute_session(session_id) do
    Repo.query!(@session_sql, [Ecto.UUID.dump!(session_id)]).num_rows + inherit(session_id)
  end
end
