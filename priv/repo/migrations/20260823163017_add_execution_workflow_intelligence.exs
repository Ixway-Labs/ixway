defmodule Ixway.Repo.Migrations.AddExecutionWorkflowIntelligence do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :detail_sample_rate, :float, null: false, default: 1.0
      add :content_sample_rate, :float, null: false, default: 1.0
      add :tail_keep_errors, :boolean, null: false, default: true
      add :tail_keep_slow_ms, :integer
    end

    create constraint(:projects, :projects_detail_sample_rate_range,
             check: "detail_sample_rate >= 0 AND detail_sample_rate <= 1"
           )

    create constraint(:projects, :projects_content_sample_rate_range,
             check: "content_sample_rate >= 0 AND content_sample_rate <= 1"
           )

    create constraint(:projects, :projects_tail_keep_slow_ms_positive,
             check: "tail_keep_slow_ms IS NULL OR tail_keep_slow_ms > 0"
           )

    alter table(:app_traces) do
      add :experiment_name, :string
      add :experiment_variant, :string
      add :cohort, :string
      add :path_fingerprint, :binary
      add :path_revision, :binary
      add :detail_sampled, :boolean, null: false, default: true
      add :content_sampled, :boolean, null: false, default: false
      add :sampling_reason, :string, null: false, default: "full"
    end

    create index(:app_traces, [:project_id, :path_fingerprint])
    create index(:app_traces, [:project_id, :experiment_name, :experiment_variant])
    create index(:app_traces, [:project_id, :cohort])

    alter table(:app_spans) do
      add :adapter, :string, null: false, default: "otlp"
      add :adapter_version, :string, null: false, default: "1"
      add :definition_name, :string
      add :definition_version, :string
      add :branch_name, :string
      add :retry_attempt, :integer
      add :detail_sampled, :boolean, null: false, default: true
      add :content_sampled, :boolean, null: false, default: false
      add :sampling_reason, :string, null: false, default: "full"
      add :payload_hash_version, :smallint, null: false, default: 1
    end

    execute(
      """
      UPDATE app_spans AS span
      SET content_sampled = TRUE
      WHERE EXISTS (
        SELECT 1 FROM app_span_contents AS content WHERE content.span_id = span.id
      )
      """,
      "UPDATE app_spans SET content_sampled = FALSE"
    )

    execute(
      """
      UPDATE app_traces AS trace
      SET content_sampled = TRUE
      WHERE EXISTS (
        SELECT 1
        FROM app_spans AS span
        WHERE span.project_id = trace.project_id
          AND span.trace_id = trace.trace_id
          AND span.content_sampled = TRUE
      )
      """,
      "UPDATE app_traces SET content_sampled = FALSE"
    )

    create index(:app_spans, [:project_id, :kind, :definition_name])
  end
end
