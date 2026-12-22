defmodule Ixway.Observe.OutputAttribution do
  @moduledoc """
  One tool call's part in an output's life: `produced`, `amended`, `pushed`,
  `opened`, `merged`, or `edited` (ADR-0067). "Committed in turn 12, pushed
  in 14, PR opened in 15" is three of these rows on one output.

  `(session_id, tool_use_id, role)` is the durable anchor; `turn_id` and
  `tool_call_id` are row pointers a thread reset nilifies and the next
  derive re-points.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  @roles ~w(produced amended pushed opened merged edited)

  schema "output_attributions" do
    field :output_id, :binary_id
    field :session_id, :binary_id
    field :tool_use_id, :string
    field :turn_id, :binary_id
    field :tool_call_id, :binary_id
    field :role, :string
    field :inserted_at, :utc_datetime_usec
  end

  @doc "The closed list of attribution roles."
  @spec roles() :: [String.t()]
  def roles, do: @roles
end
