defmodule Ixway.Efficiency.Schedule do
  @moduledoc """
  One project's detection choice and scan progress. `enabled` is what somebody
  chose for the project; nil follows the organization's `efficiency.detection`
  setting. `revision` changes with the choice and stops work queued before it.
  """
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_schedules" do
    field :project_id, :binary_id
    field :enabled, :boolean
    field :revision, :integer, default: 1
    field :last_incremental_end, :utc_datetime_usec
    field :last_refresh_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
