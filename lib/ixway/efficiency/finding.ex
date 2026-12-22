defmodule Ixway.Efficiency.Finding do
  @moduledoc "Persisted efficiency finding; written through `Ixway.Efficiency` (ADR-0201)."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_findings" do
    field :issue_id, :binary_id
    field :project_id, :binary_id
    field :virtual_key_id, :binary_id
    field :type_id, :string
    field :type_version, :string
    field :grouping_version, :string
    field :group_key, :string
    field :source, :string
    field :review_state, :string
    field :review_revision, :integer
    field :verification_state, :string
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
