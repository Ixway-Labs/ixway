defmodule Ixway.Repo.Migrations.AddExecutionSpanEventsAndSemantics do
  use Ecto.Migration

  def change do
    alter table(:app_spans) do
      add :operation_name, :string
      add :agent_role, :string
      add :provider_name, :string
      add :model_name, :string
      add :outcome, :string
      add :reason_category, :string
      add :dropped_events_count, :integer, null: false, default: 0
    end

    create index(:app_spans, [:project_id, :adapter, :operation_name])

    create table(:app_span_events, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :span_id, references(:app_spans, type: :binary_id, on_delete: :delete_all), null: false
      add :trace_id, :binary, null: false
      add :owner_span_id, :binary, null: false
      add :event_index, :integer, null: false
      add :name, :string, null: false
      add :occurred_at, :utc_datetime_usec, null: false
      add :attributes, :map, null: false, default: %{}
      add :payload_hash, :binary, null: false
      add :detail_sampled, :boolean, null: false, default: true
      add :content_state, :string, null: false, default: "none"
      add :dropped_attributes_count, :integer, null: false, default: 0
      add :observed_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:app_span_events, [:project_id, :trace_id, :owner_span_id, :event_index])
    create index(:app_span_events, [:span_id, :event_index])
    create index(:app_span_events, [:project_id, :trace_id, :occurred_at])

    create constraint(:app_span_events, :app_span_events_event_index_nonnegative,
             check: "event_index >= 0"
           )

    create constraint(:app_span_events, :app_span_events_dropped_attributes_nonnegative,
             check: "dropped_attributes_count >= 0"
           )

    create table(:app_span_event_contents, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :event_id, references(:app_span_events, type: :binary_id, on_delete: :delete_all),
        null: false

      add :attributes, :map, null: false, default: %{}
      add :purge_after, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:app_span_event_contents, [:event_id])

    create index(:app_span_event_contents, [:purge_after], where: "purge_after IS NOT NULL")
  end
end
