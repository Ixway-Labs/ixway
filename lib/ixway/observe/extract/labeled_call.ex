defmodule Ixway.Observe.Extract.LabeledCall do
  @moduledoc """
  One tool call's anchor to the label that describes it — ADR-0033's split at
  call grain (ADR-0037).

  The same sentence as `LabeledTurn` and `LabeledSession`, for the same
  measured reason, one tier down: a `CallInsight` is keyed by content, and
  10,702 selected calls on an early deployment collapse to 10,488 distinct
  digests. A single `tool_call_id` column on the label moved on every memo hit
  and left the 214 colliding calls reading as unlabeled — permanently, since
  the label they needed already existed and no further pass would mint another.

  Call grain collides *more* than turn grain, not less. The digest is name,
  input, result, and error state, so every repeated `git status` and every
  re-read of the same file hashes alike; the loss scales with how repetitive
  an operator's tooling is.

  Anchoring upserts on `tool_call_id` and touches no other call's row.
  Reingest is handled by the foreign key: a deleted `tool_calls` row takes its
  anchor with it (`ON DELETE CASCADE`), and the label survives, keyed by
  content, to re-anchor free when that content reappears.

  "Labeled" means anchored. A call with no row here does not count in any
  rollup or drill-down, which is the attached-only discipline `Insights`
  applies everywhere, expressed as a join rather than a nullable column.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.CallInsight

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "labeled_calls" do
    field :tool_call_id, :binary_id
    belongs_to :call_insight, CallInsight

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Builds one anchor. Both sides are required — a half-anchor is not a row."
  @spec changeset(anchor :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(anchor, attrs) do
    anchor
    |> cast(attrs, [:tool_call_id, :call_insight_id])
    |> validate_required([:tool_call_id, :call_insight_id])
    |> unique_constraint(:tool_call_id)
  end
end
