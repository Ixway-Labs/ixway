defmodule Ixway.Efficiency.IssueReview do
  @moduledoc "An append-only consolidated decision tied to the evidence the reviewer saw."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_issue_reviews" do
    field :issue_id, :binary_id
    field :revision, :integer
    field :actor_id, :binary_id
    field :status, :string
    field :rationale, :string
    field :remediation_ref, :string
    field :evidence_revision, :string
    field :supporting_finding_ids, {:array, :binary_id}
    field :supporting_occurrence_ids, {:array, :binary_id}
    field :redacted_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
