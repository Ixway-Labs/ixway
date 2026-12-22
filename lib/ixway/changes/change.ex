defmodule Ixway.Changes.Change do
  @moduledoc """
  One append-only configuration change to an object outside the setting and
  secret logs: a project, an envelope, a project profile, a key, a price or an
  organization routing-policy default.

  `before` and `after` are display-safe summaries chosen by the writer. They
  never hold a credential, a token hash or captured content.
  """
  use Ecto.Schema

  @subject_types ~w(project project_envelope project_profile key price price_seed routing_policy)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "configuration_changes" do
    field :subject_type, :string
    field :subject_id, :string
    field :project_id, :binary_id
    field :action, :string
    field :before, :map
    field :after, :map
    field :source, :string
    field :correlation_id, :binary_id
    field :plan_id, :binary_id
    belongs_to :changed_by, Ixway.Accounts.User
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  @doc "The subject types the log accepts, matching its CHECK constraint."
  @spec subject_types() :: [String.t()]
  def subject_types, do: @subject_types
end
