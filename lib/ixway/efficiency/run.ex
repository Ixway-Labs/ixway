defmodule Ixway.Efficiency.Run do
  @moduledoc "Persisted efficiency run; written through `Ixway.Efficiency` (ADR-0201)."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_runs" do
    field :project_id, :binary_id
    field :source, :string
    field :method_version, :string
    field :config_revision, :string
    field :config, :map
    field :coverage, :map
    field :window_start, :utc_datetime_usec
    field :window_end, :utc_datetime_usec
    field :actor_id, :binary_id
    field :snapshot_hash, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
