defmodule Ixway.Observe.ToolCall do
  @moduledoc """
  One tool invocation in an agent's accreted thread: the `tool_use` block and
  the `tool_result` that answered it, paired by the wire's `tool_use_id`.

  Either half can be absorbed first — accretion is order-independent — and a
  use with no result is a real state, not an incomplete row: an abandoned
  branch, or a turn the operator is watching live. `is_error` stays NULL until
  a result arrives, because "no result yet" and "succeeded" are different
  facts.

  Everything here is metadata computed from bytes in hand at accretion, never
  payload: `input_sha256` and `result_sha256` (canonical JSON digests of the
  call's input and its answer) say whether two calls requested the same
  operation and got the same answer, and `prompt_sha256s` is the spawn-verification anchor
  (`Ixway.Observe.ToolCalls.link_spawns/1`) precisely so the pairing works in
  a deployment that retains no content.

  It is a **list** because a spawn call can fan out (ADR-0113): Lemieux's
  `delegate` takes one to three tasks and answers with one child per task, so
  one `tool_use` carries several briefs and spawns several agents. The agent
  side of that edge is many-to-one and already was — `agents.spawning_tool_use_id`
  is a plain column — while `spawned_agent_id` here names only the **first**
  child linked, which is why `Ixway.Observe.Agent` is the authority on the
  edge and the audit reads it from that side.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "tool_calls" do
    field :session_id, :binary_id
    field :agent_id, :binary_id
    field :tool_use_id, :string
    field :tool_name, :string
    field :use_message_id, :binary_id
    field :use_block_hash, :binary
    field :result_message_id, :binary_id
    field :result_block_hash, :binary
    field :is_error, :boolean
    field :prompt_sha256s, {:array, :binary}
    field :input_sha256, :binary
    field :result_sha256, :binary
    field :spawned_agent_id, :binary_id
    # ADR-0285: a code-mode program's readability (use half) and its
    # output's script status and printed per-call statuses (result half).
    field :program_complete, :boolean
    field :script_status, :string
    field :step_errors, {:array, :boolean}
    # ADR-0286: a harness's own report beside the wire's reading.
    field :reported_error, :boolean
    field :error_source, :string
    # ADR-0289: the skill, workflow or agent type this call activated, read
    # from the use half's bytes in hand (`Ixway.Observe.Invocations`).
    field :invoked_kind, :string
    field :invoked_name, :string
    # ADR-0289 decision 6: the skill, workflow or agent type this call ran
    # under, derived after accretion (`Ixway.Observe.InvocationAttribution`).
    field :attributed_kind, :string
    field :attributed_name, :string
    field :attributed_source, :string
    field :attributed_confidence, :string

    timestamps(type: :utc_datetime_usec)
  end
end
