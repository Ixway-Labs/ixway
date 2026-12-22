defmodule Ixway.Repo.Migrations.CreateEfficiencyFindings do
  use Ecto.Migration

  def change do
    create table(:efficiency_types, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :type_id, :text, null: false
      add :type_version, :text, null: false
      add :definition_hash, :text, null: false
      add :definition, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:efficiency_types, [:type_id, :type_version])

    create table(:efficiency_runs, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :source, :text, null: false
      add :method_version, :text, null: false
      add :config_revision, :text, null: false
      add :config, :map, null: false
      add :coverage, :map, null: false
      add :window_start, :utc_datetime_usec, null: false
      add :window_end, :utc_datetime_usec, null: false
      add :actor_id, :binary_id
      add :snapshot_hash, :text, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:efficiency_runs, [:project_id, :inserted_at])

    create table(:efficiency_findings, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :virtual_key_id, references(:virtual_keys, type: :binary_id, on_delete: :delete_all),
        null: false

      add :type_id, :text, null: false
      add :type_version, :text, null: false
      add :grouping_version, :text, null: false
      add :group_key, :text, null: false
      add :source, :text, null: false
      add :review_state, :text, null: false, default: "open"
      add :review_revision, :integer, null: false, default: 0
      add :verification_state, :text, null: false, default: "not_started"
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(
             :efficiency_findings,
             [:project_id, :type_id, :grouping_version, :group_key],
             name: :efficiency_findings_group
           )

    create index(:efficiency_findings, [:project_id, :last_seen_at])
    create index(:efficiency_findings, [:virtual_key_id])

    create constraint(:efficiency_findings, :efficiency_review_state,
             check: "review_state IN ('open', 'reviewed', 'dismissed', 'resolved')"
           )

    create table(:efficiency_occurrences, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :finding_id, references(:efficiency_findings, type: :binary_id, on_delete: :delete_all),
        null: false

      add :request_id, :binary_id, null: false
      add :position, :integer, null: false
      add :block_hash, :binary, null: false
      add :requested_at, :utc_datetime_usec, null: false
      add :stored_bytes, :bigint, null: false
      add :local_tokens, :bigint
      add :tokenizer, :text
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(
             :efficiency_occurrences,
             [:finding_id, :request_id, :position, :block_hash],
             name: :efficiency_occurrence_identity
           )

    create index(:efficiency_occurrences, [:request_id, :position])

    create table(:efficiency_assessments, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :finding_id, references(:efficiency_findings, type: :binary_id, on_delete: :delete_all),
        null: false

      add :run_id, references(:efficiency_runs, type: :binary_id, on_delete: :delete_all),
        null: false

      add :revision, :integer, null: false
      add :source, :text, null: false
      add :snapshot_hash, :text, null: false
      add :evidence, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:efficiency_assessments, [:finding_id, :source, :snapshot_hash])
    create unique_index(:efficiency_assessments, [:finding_id, :revision])
    create index(:efficiency_assessments, [:run_id])

    create table(:efficiency_reviews, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :finding_id, references(:efficiency_findings, type: :binary_id, on_delete: :delete_all),
        null: false

      add :revision, :integer, null: false
      add :actor_id, :binary_id
      add :status, :text, null: false
      add :rationale, :text
      add :remediation_ref, :text
      add :redacted_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:efficiency_reviews, [:finding_id, :revision])

    create table(:efficiency_comparisons, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :finding_id, references(:efficiency_findings, type: :binary_id, on_delete: :delete_all),
        null: false

      add :later_finding_id,
          references(:efficiency_findings, type: :binary_id, on_delete: :delete_all), null: false

      add :review_revision, :integer, null: false
      add :actor_id, :binary_id
      add :state, :text, null: false
      add :reason, :text, null: false
      add :metrics, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:efficiency_comparisons, [:finding_id, :review_revision])
    create index(:efficiency_comparisons, [:later_finding_id])
  end
end
