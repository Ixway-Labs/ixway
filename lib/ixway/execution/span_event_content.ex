defmodule Ixway.Execution.SpanEventContent do
  @moduledoc "Content-bearing span-event attributes governed separately from structural telemetry."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_span_event_contents" do
    belongs_to :event, Ixway.Execution.SpanEvent
    field :attributes, :map
    field :purge_after, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
