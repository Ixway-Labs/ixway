defmodule Ixway.Efficiency.Assessment do
  @moduledoc "Persisted efficiency assessment; written through `Ixway.Efficiency` (ADR-0201)."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_assessments" do
    field :finding_id, :binary_id
    field :run_id, :binary_id
    field :revision, :integer
    field :source, :string
    field :snapshot_hash, :string
    field :evidence, :map
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
