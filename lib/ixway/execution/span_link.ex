defmodule Ixway.Execution.SpanLink do
  @moduledoc "An asynchronous or causal edge reported by an application span."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_span_links" do
    belongs_to :project, Ixway.Execution.Project
    field :trace_id, :binary
    field :span_id, :binary
    field :linked_trace_id, :binary
    field :linked_span_id, :binary
    field :attributes, :map
    field :payload_hash, :binary
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
