defmodule Ixway.Observe.NestedToolCall do
  @moduledoc """
  One call a Codex code-mode `exec` program states, derived from the parent
  `tool_calls` row's blocks (ADR-0285).

  It owns no block: its use and result are the parent's, so block hashes,
  thread order and accretion identity stay those of the wire call. `ordinal`
  is the call's position in the program text, `input_sha256` the canonical
  digest of its static first argument (NULL when the argument is dynamic),
  and `is_error` the attributed state, NULL unless the output's printed
  statuses match the program's calls one for one. Analyses read both layers
  through `Ixway.Observe.LogicalToolCall`.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "nested_tool_calls" do
    field :tool_call_id, :binary_id
    field :session_id, :binary_id
    field :agent_id, :binary_id
    field :ordinal, :integer
    field :tool_name, :string
    field :input_sha256, :binary
    field :is_error, :boolean

    timestamps(type: :utc_datetime_usec)
  end
end
