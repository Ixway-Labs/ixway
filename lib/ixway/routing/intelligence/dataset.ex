defmodule Ixway.Routing.Intelligence.Dataset do
  @moduledoc "Append-only System One dataset evidence."
  use Ecto.Schema
  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "system_one_datasets" do
    field :name, :string
    field :profile_revision, :string
    field :question_revision, :string
    field :manifest, :map
    field :actor_id, :binary_id
    field :inserted_at, :utc_datetime_usec
  end
end
