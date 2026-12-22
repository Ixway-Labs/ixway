defmodule Ixway.Routing.Plan do
  @moduledoc "An append-only compiled routing generation, including its input facts."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "routing_plans" do
    field :intent, :string
    field :document, :map
    field :valid_until, :utc_datetime
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
