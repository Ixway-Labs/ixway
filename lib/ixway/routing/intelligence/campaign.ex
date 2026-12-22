defmodule Ixway.Routing.Intelligence.Campaign do
  @moduledoc "Versioned, opt-in experiment around a frozen incumbent and judge configuration."
  use Ecto.Schema
  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "system_one_campaigns" do
    field :intent, :string
    field :phase, :string, default: "shadow"
    field :revision, :integer, default: 1
    field :config, :map
    field :phase_started_at, :utc_datetime_usec
    field :stop_reason, :string
    timestamps(type: :utc_datetime_usec)
  end
end
