defmodule Ixway.Execution.Span do
  @moduledoc "One typed execution step received from an application telemetry source."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "app_spans" do
    belongs_to :project, Ixway.Execution.Project
    belongs_to :application, Ixway.Execution.App
    field :trace_id, :binary
    field :span_id, :binary
    field :parent_span_id, :binary
    field :gateway_request_id, :binary_id
    field :name, :string
    field :kind, :string
    field :adapter, :string, default: "otlp"
    field :adapter_version, :string, default: "1"
    field :operation_name, :string
    field :agent_role, :string
    field :provider_name, :string
    field :model_name, :string
    field :outcome, :string
    field :reason_category, :string
    field :definition_name, :string
    field :definition_version, :string
    field :branch_name, :string
    field :retry_attempt, :integer
    field :otel_kind, :integer
    field :started_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :status_code, :integer
    field :status_message, :string
    field :attributes, :map
    field :resource, :map
    field :scope_name, :string
    field :scope_version, :string
    field :source, :string
    field :schema_url, :string
    field :payload_hash, :binary
    field :payload_hash_version, :integer, default: 1
    field :content_state, :string
    field :detail_sampled, :boolean, default: true
    field :content_sampled, :boolean, default: false
    field :sampling_reason, :string, default: "full"
    field :dropped_attributes_count, :integer
    field :dropped_events_count, :integer, default: 0
    field :observed_at, :utc_datetime_usec

    has_many :events, Ixway.Execution.SpanEvent, preload_order: [asc: :event_index]

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
