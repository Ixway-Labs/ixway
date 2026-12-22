defmodule Ixway.Repo.Migrations.CreateSystemOneJudgments do
  use Ecto.Migration

  def change do
    create table(:system_one_judgments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :claim_key, :text, null: false
      add :request_id, :uuid, null: false
      add :virtual_key_id, :uuid
      add :project_id, :uuid
      add :session_id, :text, null: false
      add :intent, :text, null: false
      add :generation, :text, null: false
      add :source, :text, null: false
      add :purpose, :text, null: false
      add :profile, :text, null: false
      add :profile_revision, :text, null: false
      add :question_revision, :text, null: false
      add :ask_hash, :text, null: false
      add :input_hash, :text
      add :provider, :text, null: false
      add :requested_model, :text, null: false
      add :returned_model, :text
      add :answers, :map, default: %{}, null: false
      add :usage, :map, default: %{}, null: false
      add :verdict, :text, default: "pending", null: false
      add :reason, :text
      add :judge_request_id, :uuid
      add :latency_ms, :integer
      add :source_requested_at, :utc_datetime_usec, null: false
      add :judged_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:system_one_judgments, [:claim_key])
    create index(:system_one_judgments, [:intent, :source, :inserted_at])
    create index(:system_one_judgments, [:updated_at, :id])
    create index(:system_one_judgments, [:inserted_at, :id])

    create index(:system_one_judgments, [:session_id, :intent, :generation, :ask_hash],
             name: :system_one_live_escalations,
             where: "source = 'live' AND verdict = 'escalate'"
           )

    create constraint(:system_one_judgments, :system_one_source,
             check: "source IN ('live', 'offline')"
           )

    create constraint(:system_one_judgments, :system_one_purpose,
             check: "purpose IN ('task', 'answer')"
           )
  end
end
