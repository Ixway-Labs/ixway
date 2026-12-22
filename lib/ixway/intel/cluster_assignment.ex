defmodule Ixway.Intel.ClusterAssignment do
  @moduledoc """
  One fingerprint's membership in the current clustering run. Replaced with
  the run (attribution convention); `distance` is Euclidean to the assigned
  centroid, recorded so readers can distinguish core members from the tail
  without re-deriving anything.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "cluster_assignments" do
    belongs_to :turn_fingerprint, Ixway.Intel.TurnFingerprint
    belongs_to :prompt_cluster, Ixway.Intel.PromptCluster
    field :distance, :float

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
