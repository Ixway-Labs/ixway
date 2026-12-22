defmodule Ixway.Execution.SpanEvent do
  @moduledoc "A bounded structural OpenTelemetry event owned by one execution span."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "app_span_events" do
    belongs_to :project, Ixway.Execution.Project
    belongs_to :span, Ixway.Execution.Span
    field :trace_id, :binary
    field :owner_span_id, :binary
    field :event_index, :integer
    field :name, :string
    field :occurred_at, :utc_datetime_usec
    field :attributes, :map
    field :payload_hash, :binary
    field :detail_sampled, :boolean, default: true
    field :content_state, :string, default: "none"
    field :dropped_attributes_count, :integer, default: 0
    field :observed_at, :utc_datetime_usec

    has_one :content, Ixway.Execution.SpanEventContent, foreign_key: :event_id

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
