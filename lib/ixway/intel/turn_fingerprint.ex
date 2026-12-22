defmodule Ixway.Intel.TurnFingerprint do
  @moduledoc """
  One fingerprint of one turn's content, in one generation.

  Keyed by the *content-only* digest hash — `Digest.build(messages)` with no
  detector candidates, deliberately narrower than `turn_insights.digest_hash`
  (which folds candidates in so a detector change re-labels): a detector
  change must not force re-embedding. The two tiers join through their turn
  anchors, never by comparing hashes.

  The generation triple is NOT NULL from row one (ADR-0023): a corpus that
  cannot say which model produced it cannot be fixed later. `embedding` is
  the raw f32 vector (native endianness — the column is node-local working
  state for clustering and the ladder, not a wire format) and never leaves
  the deployment; `fingerprint` is the packed, DP-noised code — the only
  contribution artifact.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "turn_fingerprints" do
    field :digest_hash, :binary
    field :model_id, :string
    field :model_revision, :string
    field :pipeline_version, :string
    field :dims, :integer
    field :embedding, :binary
    field :bits, :integer
    field :epsilon, :float
    field :fingerprint, :binary

    timestamps(type: :utc_datetime_usec)
  end

  @required [
    :digest_hash,
    :model_id,
    :model_revision,
    :pipeline_version,
    :dims,
    :embedding,
    :bits,
    :epsilon,
    :fingerprint
  ]

  @doc "Attrs come from `Ixway.Intel`, already shaped; this enforces presence."
  @spec changeset(fingerprint :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(fingerprint, attrs) do
    fingerprint
    |> cast(attrs, @required)
    |> validate_required(@required)
    |> unique_constraint([:digest_hash, :model_id, :model_revision, :pipeline_version])
  end

  @doc "Decodes the stored embedding column back to a `{dims}` f32 tensor."
  @spec embedding_tensor(row :: t()) :: Nx.Tensor.t()
  def embedding_tensor(%__MODULE__{embedding: binary, dims: dims}) do
    binary |> Nx.from_binary(:f32) |> Nx.reshape({dims})
  end
end
