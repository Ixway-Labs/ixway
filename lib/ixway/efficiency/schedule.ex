defmodule Ixway.Efficiency.Schedule do
  @moduledoc "Explicit project opt-in and durable human custody for recurring analysis."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_schedules" do
    field :project_id, :binary_id
    field :custodian_id, :binary_id
    field :enabled, :boolean, default: false
    field :revision, :integer, default: 1
    field :last_incremental_end, :utc_datetime_usec
    field :last_refresh_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
