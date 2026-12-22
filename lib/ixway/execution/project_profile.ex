defmodule Ixway.Execution.ProjectProfile do
  @moduledoc """
  A routing profile a project built under build mode (ADR-0250 decision 3).

  `document` is one intent object in the topology document's own shape, so
  it decodes through `Ixway.Operator.GatewayConfig.runtime_intent!/1` like
  any other. Its name is `<project-slug>/…`, unique across the deployment.
  Whether it may route, and to what, is decided when it is projected
  (`Ixway.Execution.ProjectProfiles`), against the envelope as it is then.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "project_routing_profiles" do
    field :project_id, :binary_id
    field :name, :string
    field :document, :map
    field :revision, :integer, default: 1

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  @spec changeset(t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(profile, attrs) do
    profile
    |> cast(attrs, [:name, :document])
    |> validate_required([:project_id, :name, :document])
    |> unique_constraint(:name, message: "is already a profile")
    |> foreign_key_constraint(:project_id)
  end
end
