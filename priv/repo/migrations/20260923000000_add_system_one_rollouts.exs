defmodule Ixway.Repo.Migrations.AddSystemOneRollouts do
  use Ecto.Migration

  def change do
    execute(
      "ALTER TABLE system_one_judgments DROP CONSTRAINT system_one_source, ADD CONSTRAINT system_one_source CHECK (source IN ('live', 'offline', 'probe'))",
      "ALTER TABLE system_one_judgments DROP CONSTRAINT system_one_source, ADD CONSTRAINT system_one_source CHECK (source IN ('live', 'offline'))"
    )

    alter table(:system_one_judgments) do
      add :archived_at, :utc_datetime_usec
      add :timings, :map, null: false, default: %{}
      add :campaign_id, :uuid
      add :reserved_usd, :decimal
      add :attempted_at, :utc_datetime_usec
    end

    create index(:system_one_judgments, [:profile, :attempted_at])
    create index(:system_one_judgments, [:campaign_id, :inserted_at])

    create table(:system_one_campaigns, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :intent, :text, null: false
      add :phase, :text, null: false, default: "shadow"
      add :revision, :integer, null: false, default: 1
      add :config, :map, null: false
      add :phase_started_at, :utc_datetime_usec, null: false
      add :stop_reason, :text
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:system_one_campaigns, [:intent],
             where: "phase <> 'stopped'",
             name: :system_one_active_campaign
           )

    create constraint(:system_one_campaigns, :system_one_phase,
             check: "phase IN ('shadow', 'canary', 'active', 'stopped')"
           )

    create table(:system_one_campaign_events, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :campaign_id, references(:system_one_campaigns, type: :binary_id), null: false
      add :actor_id, :uuid
      add :action, :text, null: false
      add :evidence, :map, null: false, default: %{}
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:system_one_campaign_events, [:campaign_id, :inserted_at])

    create index(
             :gateway_requests,
             [
               "(routing_decision->'feature_values'->'system_one_observer'->>'campaign_id')",
               :requested_at
             ],
             name: :gateway_system_one_campaign,
             where: "routing_decision->'feature_values'->'system_one_observer' IS NOT NULL"
           )

    create table(:system_one_datasets, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :text, null: false
      add :profile_revision, :text, null: false
      add :question_revision, :text, null: false
      add :manifest, :map, null: false
      add :actor_id, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create table(:system_one_labels, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :dataset_id, references(:system_one_datasets, type: :binary_id), null: false
      add :judgment_id, :uuid, null: false
      add :question, :text, null: false
      add :value, :integer, null: false
      add :source, :text, null: false
      add :rubric, :text, null: false
      add :evidence_ref, :text, null: false
      add :split, :text, null: false
      add :actor_id, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:system_one_labels, [:dataset_id, :judgment_id, :question])
    create constraint(:system_one_labels, :system_one_label_value, check: "value IN (0, 1)")

    create table(:system_one_outcomes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :campaign_id, references(:system_one_campaigns, type: :binary_id), null: false
      add :request_id, :uuid, null: false
      add :unit_key, :text, null: false
      add :unit_kind, :text, null: false
      add :outcome, :text, null: false
      add :source, :text, null: false
      add :rubric, :text, null: false
      add :evidence_ref, :text, null: false
      add :actor_id, :uuid
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:system_one_outcomes, [:campaign_id, :unit_key])
  end
end
