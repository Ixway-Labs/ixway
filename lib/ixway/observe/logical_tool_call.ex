defmodule Ixway.Observe.LogicalToolCall do
  @moduledoc """
  The `logical_tool_calls` view: every wire call and every call nested in a
  code-mode program (ADR-0285), read-only.

  A nested row carries its parent's use and result blocks, messages and
  `result_sha256`, and `parent_id` names the parent. A wire row whose program
  produced nested rows has `has_nested` true; an analysis of *operations*
  reads the nested rows instead of it, while one asking whether a tool was
  *called at all* reads every row.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "logical_tool_calls" do
    field :session_id, :binary_id
    field :agent_id, :binary_id
    field :tool_use_id, :string
    field :parent_id, :binary_id
    field :ordinal, :integer
    field :tool_name, :string
    field :input_sha256, :binary
    field :is_error, :boolean
    field :result_sha256, :binary
    field :use_message_id, :binary_id
    field :use_block_hash, :binary
    field :result_message_id, :binary_id
    field :result_block_hash, :binary
    field :has_nested, :boolean
  end
end
