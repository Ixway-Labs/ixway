defmodule Ixway.Execution.Artifact do
  @moduledoc "Metadata for a work product produced by an application execution."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_artifacts" do
    belongs_to :project, Ixway.Execution.Project
    field :trace_id, :binary
    field :span_id, :binary
    field :name, :string
    field :kind, :string
    field :uri, :string
    field :content_hash, :binary
    field :metadata, :map
    field :observed_at, :utc_datetime_usec
    field :idempotency_key, :binary
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
