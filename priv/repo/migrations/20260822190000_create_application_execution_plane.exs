defmodule Ixway.Repo.Migrations.CreateApplicationExecutionPlane do
  use Ecto.Migration

  @default_project_id "00000000-0000-0000-0000-000000000001"

  def change do
    create table(:projects, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :slug, :string, null: false
      add :name, :string, null: false
      add :status, :string, null: false, default: "active"
      add :content_tier, :string, null: false, default: "metadata_only"
      add :content_days, :integer
      add :max_batch_bytes, :integer, null: false, default: 2_097_152
      add :max_spans_per_batch, :integer, null: false, default: 1_000
      add :max_attribute_bytes, :integer, null: false, default: 65_536
      add :spans_per_second, :integer, null: false, default: 5_000

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:projects, [:slug])

    execute(
      """
      INSERT INTO projects
        (id, slug, name, status, content_tier, max_batch_bytes,
         max_spans_per_batch, max_attribute_bytes, spans_per_second,
         inserted_at, updated_at)
      VALUES
        ('#{@default_project_id}', 'default', 'Default', 'active',
         'metadata_only', 2097152, 1000, 65536, 5000,
         timezone('utc', now()), timezone('utc', now()))
      """,
      "DELETE FROM projects WHERE id = '#{@default_project_id}'"
    )

    alter table(:virtual_keys) do
      add :project_id,
          references(:projects, type: :binary_id, on_delete: :restrict),
          null: false,
          default: @default_project_id
    end

    create index(:virtual_keys, [:project_id])

    alter table(:gateway_requests) do
      add :project_id,
          references(:projects, type: :binary_id, on_delete: :restrict),
          null: false,
          default: @default_project_id

      add :application_name, :string
      add :environment, :string
      add :release, :string
      add :workflow_name, :string
      add :workflow_version, :string
      add :conversation_id, :string
      add :trace_id, :binary
      add :caller_span_id, :binary
      add :trace_flags, :integer
      add :tracestate_hash, :binary
      add :capture_provenance, :map
    end

    create index(:gateway_requests, [:project_id, :trace_id, :caller_span_id])
    create index(:gateway_requests, [:project_id, :application_name, :requested_at])

    create table(:telemetry_credentials, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :name, :string, null: false
      add :token_hash, :binary, null: false
      add :status, :string, null: false, default: "active"
      add :scopes, {:array, :string}, null: false, default: ["traces", "annotations"]

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:telemetry_credentials, [:token_hash])
    create unique_index(:telemetry_credentials, [:project_id, :name])

    create table(:applications, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :name, :string, null: false
      add :service_namespace, :string, null: false, default: ""
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:applications, [:project_id, :name, :service_namespace])
    create index(:applications, [:project_id, :last_seen_at])

    create table(:app_traces, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :application_id,
          references(:applications, type: :binary_id, on_delete: :delete_all),
          null: false

      add :trace_id, :binary, null: false
      add :root_span_id, :binary
      add :name, :string
      add :environment, :string
      add :release, :string
      add :workflow_name, :string
      add :workflow_version, :string
      add :conversation_id, :string
      add :started_at, :utc_datetime_usec, null: false
      add :ended_at, :utc_datetime_usec
      add :status_code, :integer
      add :span_count, :integer, null: false, default: 0
      add :sampled, :boolean, null: false, default: true

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:app_traces, [:project_id, :trace_id])
    create index(:app_traces, [:application_id, :started_at])
    create index(:app_traces, [:project_id, :workflow_name, :workflow_version])
    create index(:app_traces, [:project_id, :environment, :release])

    create table(:app_spans, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :application_id,
          references(:applications, type: :binary_id, on_delete: :delete_all),
          null: false

      add :trace_id, :binary, null: false
      add :span_id, :binary, null: false
      add :parent_span_id, :binary
      add :gateway_request_id, :binary_id
      add :name, :string, null: false
      add :kind, :string, null: false, default: "custom"
      add :otel_kind, :integer
      add :started_at, :utc_datetime_usec, null: false
      add :ended_at, :utc_datetime_usec, null: false
      add :status_code, :integer
      add :status_message, :string
      add :attributes, :map, null: false, default: %{}
      add :resource, :map, null: false, default: %{}
      add :scope_name, :string
      add :scope_version, :string
      add :source, :string, null: false
      add :schema_url, :string
      add :payload_hash, :binary, null: false
      add :content_state, :string, null: false, default: "none"
      add :dropped_attributes_count, :integer, null: false, default: 0
      add :observed_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:app_spans, [:project_id, :trace_id, :span_id])
    create index(:app_spans, [:application_id, :started_at])
    create index(:app_spans, [:project_id, :kind, :started_at])
    create index(:app_spans, [:project_id, :parent_span_id])

    create index(:app_spans, [:project_id, :gateway_request_id],
             where: "gateway_request_id IS NOT NULL"
           )

    create table(:app_span_contents, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :span_id, references(:app_spans, type: :binary_id, on_delete: :delete_all), null: false
      add :attributes, :map, null: false, default: %{}
      add :purge_after, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:app_span_contents, [:span_id])
    create index(:app_span_contents, [:purge_after], where: "purge_after IS NOT NULL")

    create table(:app_span_links, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :trace_id, :binary, null: false
      add :span_id, :binary, null: false
      add :linked_trace_id, :binary, null: false
      add :linked_span_id, :binary, null: false
      add :attributes, :map, null: false, default: %{}
      add :payload_hash, :binary, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:app_span_links, [
             :project_id,
             :trace_id,
             :span_id,
             :linked_trace_id,
             :linked_span_id,
             :payload_hash
           ])

    create table(:gateway_request_correlations, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :gateway_request_id, :binary_id, null: false
      add :trace_id, :binary, null: false
      add :span_id, :binary, null: false
      add :method, :string, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:gateway_request_correlations, [
             :project_id,
             :gateway_request_id,
             :trace_id,
             :span_id
           ])

    create index(:gateway_request_correlations, [:project_id, :trace_id, :span_id])
    create index(:gateway_request_correlations, [:project_id, :gateway_request_id])

    create table(:execution_ingest_conflicts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :kind, :string, null: false
      add :identity, :map, null: false
      add :existing_hash, :binary, null: false
      add :incoming_hash, :binary, null: false
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
      add :occurrences, :integer, null: false, default: 1
    end

    create unique_index(:execution_ingest_conflicts, [
             :project_id,
             :kind,
             :existing_hash,
             :incoming_hash
           ])

    create table(:outcome_annotations, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :trace_id, :binary, null: false
      add :name, :string, null: false
      add :value_type, :string, null: false
      add :value_number, :decimal
      add :value_text, :string
      add :value_boolean, :boolean
      add :value_json, :map
      add :unit, :string
      add :eligible, :boolean, null: false
      add :source_kind, :string, null: false
      add :rubric_name, :string, null: false
      add :rubric_version, :string, null: false
      add :evidence_ref, :string
      add :observed_at, :utc_datetime_usec, null: false
      add :idempotency_key, :binary, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:outcome_annotations, [:project_id, :idempotency_key])
    create index(:outcome_annotations, [:project_id, :trace_id, :name])

    create table(:app_feedback, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :trace_id, :binary, null: false
      add :span_id, :binary
      add :name, :string, null: false
      add :score, :decimal
      add :label, :string
      add :comment, :string
      add :source_kind, :string, null: false
      add :rubric_version, :string
      add :observed_at, :utc_datetime_usec, null: false
      add :idempotency_key, :binary, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:app_feedback, [:project_id, :idempotency_key])
    create index(:app_feedback, [:project_id, :trace_id, :span_id])

    create table(:app_artifacts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :trace_id, :binary, null: false
      add :span_id, :binary
      add :name, :string, null: false
      add :kind, :string, null: false
      add :uri, :string
      add :content_hash, :binary
      add :metadata, :map, null: false, default: %{}
      add :observed_at, :utc_datetime_usec, null: false
      add :idempotency_key, :binary, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:app_artifacts, [:project_id, :idempotency_key])
    create index(:app_artifacts, [:project_id, :trace_id, :span_id])
  end
end
