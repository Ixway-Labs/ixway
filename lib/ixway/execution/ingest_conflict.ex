defmodule Ixway.Execution.IngestConflict do
  @moduledoc "A visible conflicting re-delivery at an immutable source identity."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "execution_ingest_conflicts" do
    belongs_to :project, Ixway.Execution.Project
    field :kind, :string
    field :identity, :map
    field :existing_hash, :binary
    field :incoming_hash, :binary
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :occurrences, :integer
  end

  @type t :: %__MODULE__{}
end
