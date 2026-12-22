defmodule Ixway.SavedViews.SavedView do
  @moduledoc "A page id and that page's canonical URL params, kept under a name. See `Ixway.SavedViews`."

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "saved_views" do
    field :name, :string
    field :page, :string
    field :params, :map, default: %{}
    field :visibility, Ecto.Enum, values: [:personal, :organization], default: :personal
    belongs_to :owner, Ixway.Accounts.User

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  @spec changeset(view :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(view, attrs) do
    view
    |> cast(attrs, [:name, :page, :params])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name, :page])
    |> validate_length(:name, min: 1, max: 120)
    |> validate_format(:page, ~r/\A[a-z][a-z0-9_]{0,63}\z/)
    |> unique_constraint([:owner_id, :name],
      error_key: :name,
      message: "you already have a view with this name"
    )
    |> check_constraint(:visibility, name: :saved_views_visibility_check)
  end
end
