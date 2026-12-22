defmodule Ixway.Execution.SpanContent do
  @moduledoc "Content-bearing span attributes governed separately from structural telemetry."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_span_contents" do
    belongs_to :span, Ixway.Execution.Span
    field :attributes, :map
    field :purge_after, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
