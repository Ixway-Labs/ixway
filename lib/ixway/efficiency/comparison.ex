defmodule Ixway.Efficiency.Comparison do
  @moduledoc "Persisted efficiency comparison; written through `Ixway.Efficiency` (ADR-0201)."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_comparisons" do
    field :finding_id, :binary_id
    field :later_finding_id, :binary_id
    field :review_revision, :integer
    field :actor_id, :binary_id
    field :state, :string
    field :reason, :string
    field :metrics, :map
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
