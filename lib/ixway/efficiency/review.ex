defmodule Ixway.Efficiency.Review do
  @moduledoc "Persisted efficiency review; written through `Ixway.Efficiency` (ADR-0201)."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_reviews" do
    field :finding_id, :binary_id
    field :revision, :integer
    field :actor_id, :binary_id
    field :status, :string
    field :rationale, :string
    field :remediation_ref, :string
    field :redacted_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
