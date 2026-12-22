defmodule Ixway.Dashboards.Dashboard do
  @moduledoc """
  A user-built dashboard: an ordered list of widgets, each a query spec (or a
  saved query) plus a visualization. See `Ixway.Dashboards`.

  A widget is a map with string keys, as stored:

      %{"id" => uuid, "title" => "Spend by model",
        "spec" => %{...} | "saved_query_id" => uuid,
        "viz" => "auto" | "line" | "stacked" | "bar" | "donut" | "table",
        "width" => 1..3}
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "dashboards" do
    field :name, :string
    field :visibility, Ecto.Enum, values: [:personal, :shared], default: :personal
    field :widgets, Ixway.Dashboards.Widgets, default: []
    belongs_to :owner, Ixway.Accounts.User

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  @spec changeset(dashboard :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(dashboard, attrs) do
    dashboard
    |> cast(attrs, [:name, :visibility, :widgets])
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: 120)
    |> unique_constraint([:owner_id, :name])
    |> check_constraint(:visibility, name: :dashboards_visibility_check)
  end
end
