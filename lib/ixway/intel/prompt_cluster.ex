defmodule Ixway.Intel.PromptCluster do
  @moduledoc """
  One cluster from one clustering run over one generation's embeddings.

  Rows follow the *attribution* convention, not the insight one: a cluster
  describes a run, not a piece of content, so a re-cluster replaces the
  generation's rows wholesale (`Ixway.Intel.Clustering`). `config_version`
  names the recipe — k, seed, silhouette — so a changed recipe is a
  detectable re-run, never silent drift. The recommender names these
  rows, which is why identity (generation triple + index + config) is
  explicit rather than implied by insertion order.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "prompt_clusters" do
    field :model_id, :string
    field :model_revision, :string
    field :pipeline_version, :string
    field :cluster_index, :integer
    field :size, :integer
    field :centroid, :binary
    field :config_version, :string

    timestamps(type: :utc_datetime_usec)
  end
end
