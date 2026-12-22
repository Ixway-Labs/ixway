defmodule Ixway.Capabilities.Current do
  @moduledoc """
  The resolved projection: one row per `(model_ref, task_class,
  complexity_level)`, rebuilt from the live rows of *enabled* sources after
  every ingest.

  It is a real table rather than a view because it is what
  `Ixway.Capabilities.warm/0` reads into the request path's ETS, and because
  an aggregate that cannot be inspected between rebuilds cannot be argued
  with. Every column exists to make the number answerable: `sources` names
  its parents, `agreement` says how far they disagreed, the `observed_at`
  band says how old the youngest and oldest inputs were, and `confidence` is
  the minimum of its parents' — downgraded when agreement is poor or the
  sample behind it is small.

  `stratified` is `complexity_level != "unstratified"`. A publisher that did
  not label its items by difficulty did not measure a level, and filing its
  aggregate under `routine` because most items probably are would invent the
  axis the table exists for (ADR-0084 decision 1).
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "capability_current" do
    field :model_ref, :string
    field :task_class, :string
    field :complexity_level, :string

    field :score, :float
    field :n_sources, :integer
    field :sources, {:array, :string}
    field :agreement, :float
    field :oldest_observed_at, :utc_datetime_usec
    field :newest_observed_at, :utc_datetime_usec
    field :min_sample_n, :integer
    field :confidence, :string
    field :stratified, :boolean

    timestamps(type: :utc_datetime_usec)
  end
end
