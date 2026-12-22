defmodule Ixway.SavedQueries.SavedQuery do
  @moduledoc "A named query spec a user keeps. See `Ixway.SavedQueries`."

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "saved_queries" do
    field :name, :string
    field :spec, :map
    field :shape, :string
    field :shared, :boolean, default: false
    field :pinned, :boolean, default: false, virtual: true
    belongs_to :project, Ixway.Execution.Project
    belongs_to :owner, Ixway.Accounts.User

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  @spec changeset(saved :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(saved, attrs) do
    saved
    |> cast(attrs, [:name, :spec, :shape, :shared, :project_id])
    |> validate_required([:name, :spec])
    |> validate_length(:name, min: 1, max: 120)
    |> unique_constraint([:owner_id, :name])
    |> foreign_key_constraint(:project_id)
    |> check_constraint(:project_id, name: :saved_queries_shared_project_check)
  end
end
