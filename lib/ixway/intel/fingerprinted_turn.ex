defmodule Ixway.Intel.FingerprintedTurn do
  @moduledoc """
  The anchor (ADR-0033's split, at fingerprint grain): one row per turn,
  many turns to one fingerprint wherever content recurred. "Fingerprinted"
  means anchored — coverage queries join this table, never a nullable
  column. CASCADEs from `messages` so reingest drops anchors and the next
  pass re-anchors by content hash at zero model calls.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "fingerprinted_turns" do
    field :turn_id, :binary_id
    belongs_to :turn_fingerprint, Ixway.Intel.TurnFingerprint

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
