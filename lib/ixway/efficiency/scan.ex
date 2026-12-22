defmodule Ixway.Efficiency.Scan do
  @moduledoc "A fixed-window traversal checkpoint, committed atomically with each evidence import."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_scans" do
    field :project_id, :binary_id
    field :schedule_id, :binary_id
    field :schedule_revision, :integer
    field :actor, :map, default: %{}
    field :mode, :string
    field :status, :string, default: "pending"
    field :options, :map, default: %{}
    field :window_start, :utc_datetime_usec
    field :window_end, :utc_datetime_usec
    field :selection_start, :utc_datetime_usec
    field :cursor, :map
    field :revision, :integer, default: 0
    field :pages, :integer, default: 0
    field :requests, :integer, default: 0
    field :positions, :integer, default: 0
    field :coverage, :map, default: %{}
    field :last_error, :string
    field :completed_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
