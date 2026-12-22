defmodule Ixway.Repo.Migrations.CreateEscalationJudgments do
  use Ecto.Migration

  def change do
    create table(:escalation_judgments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :request_id, :binary_id, null: false
      add :session_id, :text, null: false
      add :intent, :text, null: false
      add :generation, :text, null: false
      add :source, :text, null: false
      add :verdict, :text, null: false, default: "pending"
      add :reason, :text
      add :judge_request_id, :binary_id
      add :latency_ms, :integer
      add :input_hash, :text
      add :judged_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:escalation_judgments, [:request_id, :intent, :generation, :source])

    create index(:escalation_judgments, [:session_id, :intent, :generation],
             where: "verdict = 'escalate' AND source = 'live'",
             name: :escalation_live_latches
           )

    create constraint(:escalation_judgments, :escalation_verdict,
             check:
               "verdict IN ('pending', 'adequate', 'escalate', 'unknown', 'excluded', 'error')"
           )

    create constraint(:escalation_judgments, :escalation_source,
             check: "source IN ('live', 'offline')"
           )
  end
end
