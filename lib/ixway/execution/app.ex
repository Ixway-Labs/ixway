defmodule Ixway.Execution.App do
  @moduledoc "A stable application or service identity within one telemetry project."

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "applications" do
    belongs_to :project, Ixway.Execution.Project
    field :name, :string
    field :service_namespace, :string, default: ""
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Explicit registration uses the same stable identity as telemetry ingestion."
  @spec changeset(app :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(app, attrs) do
    app
    |> cast(attrs, [:name, :service_namespace])
    |> validate_required([:name])
    |> validate_length(:name, max: 160, count: :codepoints)
    |> validate_length(:service_namespace, max: 160, count: :codepoints)
    |> unique_constraint([:project_id, :name, :service_namespace])
  end
end
