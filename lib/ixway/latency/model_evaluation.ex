defmodule Ixway.Latency.ModelEvaluation do
  @moduledoc """
  One append-only learned-vs-analytic evaluation for one backend.

  Rejected rows are retained intentionally. They are the evidence that a
  learned model did not feed routing, rather than an absence that could mean
  training never ran.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "latency_model_evaluations" do
    field :backend_id, :string
    field :algorithm_version, :string
    field :feature_schema, {:array, :string}
    field :model, :map
    field :window_start, :utc_datetime_usec
    field :window_end, :utc_datetime_usec
    field :train_samples, :integer
    field :test_samples, :integer
    field :analytic_mape, :float
    field :learned_mape, :float
    field :accepted, :boolean

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
