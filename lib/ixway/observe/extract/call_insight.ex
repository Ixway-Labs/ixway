defmodule Ixway.Observe.Extract.CallInsight do
  @moduledoc """
  One labeled tool call — the sampled call-level tier (ADR-0030, locked
  decision 5): a one-line intent label on a call that crossed a threshold
  (top-N tokens, errored, operator-listed tool), so drill-down insight lands
  where a reader is actually looking without a per-call cost floor.

  Same identity discipline as `TurnInsight`, including its correction: the
  label is a property of the call's *content*, so `digest_hash` is the whole
  of its identity and the anchoring lives one table over, in `LabeledCall`
  (ADR-0037). This row names no call at all — it cannot, because it describes
  every call whose content hashes to it, and on one deployment that was
  10,702 calls over 10,488 digests.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Ixway.Observe.Extract.Taxonomy

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "call_insights" do
    field :digest_hash, :binary
    field :summary, :string
    field :model_id, :string
    field :backend_id, :string
    field :taxonomy_version, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Builds the row; the taxonomy version is stamped here, never trusted."
  @spec changeset(insight :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(insight, attrs) do
    insight
    |> cast(Map.put(attrs, :taxonomy_version, Taxonomy.version()), [
      :digest_hash,
      :summary,
      :model_id,
      :backend_id,
      :taxonomy_version
    ])
    |> update_change(:summary, &String.trim/1)
    |> validate_required([
      :digest_hash,
      :summary,
      :model_id,
      :backend_id,
      :taxonomy_version
    ])
    |> unique_constraint(:digest_hash)
  end
end
