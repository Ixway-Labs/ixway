defmodule Ixway.Observe.Extract.LabeledSession do
  @moduledoc """
  One session's anchor to the label that describes it — ADR-0033's split at
  session grain (ADR-0034).

  The same sentence as `LabeledTurn`, for the same measured reason: a
  `SessionInsight` is keyed by content, and 79 of an early deployment's
  235 sessions share a key with another session. A single `session_id` column
  on the label would move on every memo hit and leave those 79 reading as
  unlabeled — the 43% undercount defect, reproduced one grain up.

  Anchoring upserts on `session_id` and touches no other session's row.
  Reingest is handled by the foreign key: a deleted session takes its anchor
  with it, and the label survives, keyed by content, to re-anchor free if
  that content reappears.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.SessionInsight

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "labeled_sessions" do
    field :session_id, :binary_id
    belongs_to :session_insight, SessionInsight

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Builds one anchor. Both sides are required — a half-anchor is not a row."
  @spec changeset(anchor :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(anchor, attrs) do
    anchor
    |> cast(attrs, [:session_id, :session_insight_id])
    |> validate_required([:session_id, :session_insight_id])
    |> unique_constraint(:session_id)
  end
end
