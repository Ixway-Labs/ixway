defmodule Ixway.Observe.Extract.LabeledTurn do
  @moduledoc """
  One turn's anchor to the label that describes it (ADR-0033).

  `TurnInsight` is keyed by `digest_hash` — the label is a property of the
  turn's *content*, not of the row that happens to hold it. This table is the
  other half of that sentence: one row per turn, unique on `turn_id`, so the
  same label can name every turn whose content hashes to it. A plane where
  the same task recurs has many such turns; before this table existed, each
  memo hit moved the single anchor and left its predecessor reading as
  unlabeled.

  Anchoring is an upsert on `turn_id`, and it never touches another turn's
  row: no other turn stopped being described by the label. Reingest is
  handled by the foreign key rather than by repair logic — the deleted
  boundary message takes its anchor with it (`ON DELETE CASCADE`), and the
  next labeling pass re-anchors by digest hash at zero backend calls.

  "Labeled" means anchored. A turn with no row here does not count in any
  rollup, which is the attached-only discipline `Insights` applies
  everywhere, expressed as a join rather than a nullable column.

  `provisional` identifies an in-memory observation of a still-running turn.
  A complete label can replace it; an observation cannot replace a complete
  label. Readers must carry this distinction into prose and session digests.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.TurnInsight

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "labeled_turns" do
    field :turn_id, :binary_id
    field :provisional, :boolean, default: false
    belongs_to :turn_insight, TurnInsight

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Builds one anchor. Both sides are required — a half-anchor is not a row."
  @spec changeset(anchor :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(anchor, attrs) do
    anchor
    |> cast(attrs, [:turn_id, :turn_insight_id, :provisional])
    |> validate_required([:turn_id, :turn_insight_id])
    |> unique_constraint(:turn_id)
  end
end
