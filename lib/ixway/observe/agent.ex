defmodule Ixway.Observe.Agent do
  @moduledoc """
  One actor within a session: the main loop, or a subagent it spawned.

  The `utility` and `compaction` kinds are request-scoped analysis lanes
  (ADR-0188), not harness actors. They never claim parents or spawned agents,
  and they never supply a conversation's inherited thread.

  The main loop asserts no agent id, so its identity is the session plus the
  absence of one — which is why `agent_key` is nullable and the unique index
  treats NULLs as equal.

  ## The parent edge, and why a root is not simply "asserts no key"

  `parent_agent_key` is what the client asserted
  (`x-ixway-parent-agent-id` / `x-claude-code-parent-agent-id`);
  `parent_agent_id` is that edge once the parent's own row exists. Both, for
  the reason `Ixway.Observe.ToolCall` carries both `tool_use_id` and
  `spawned_agent_id`: a child can accrete before its parent's first request
  does, and an assertion that resolves to nothing is still evidence worth
  keeping. A parent named but never seen is deliberately **not** inserted —
  an agent with no traffic has no span and no messages, and drawing an empty
  lane for it would be inventing an actor.

  `kind` stays `subagent` for any asserted key, because the one harness with
  real captured traffic (Claude Code) labels its children and never its root:
  reading "asserts no parent" as "is the root" would have re-filed every
  subagent in the reference corpus as a main loop. A harness that labels
  *every* actor, root included, is the case that rule gets wrong, and
  `Ixway.Observe.Agents.reconcile/1` is what fixes it — an agent another
  agent claims as its parent, which claims no parent itself, is promoted to
  `main`. That is a property of the session's whole edge set rather than of
  one request, so it is computed where every other cross-request fact is:
  after accretion, idempotently, converging under concurrent derives
  (ADR-0113).

  The spawn-edge columns (`spawning_tool_use_id`, `spawn_confidence`,
  `spawn_method`) are written by `Ixway.Observe.ToolCalls.link_spawns/1`
  (ADR-0026): `verified` means one of the call's brief hashes equalled the
  child's opening text hash, `inferred` means a brief appeared *within* that
  opening message, and `temporal` means the pairing was accretion order alone
  and could be wrong — which is exactly why the confidence is stored beside
  the edge rather than implied by it. Several agents may name one
  `spawning_tool_use_id`: a spawn call can brief more than one child, and this
  side of the edge is the authority (ADR-0113). Rows written before the
  tool-call layer hold NULLs until `mix ixway.reingest --reset-accretion`.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "agents" do
    field :session_id, :binary_id
    field :agent_key, :string
    field :kind, :string
    field :parent_agent_key, :string
    field :parent_agent_id, :binary_id
    field :spawning_tool_use_id, :string
    field :spawn_confidence, :string
    field :spawn_method, :string
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
