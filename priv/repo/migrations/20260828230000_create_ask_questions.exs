defmodule Ixway.Repo.Migrations.CreateAskQuestions do
  use Ecto.Migration

  @moduledoc """
  Ask (ADR-0069): the third `role:` value settles as `ixway_ask`, and one
  audit row per question joins those ledger rows to what was asked, what
  ran, and what it cost.
  """

  def up do
    drop constraint(:gateway_requests, :gateway_requests_request_class_known)

    create constraint(:gateway_requests, :gateway_requests_request_class_known,
             check: """
             request_class IS NULL OR request_class IN
               ('subagent', 'compaction', 'utility', 'main', 'ixway_extraction',
                'ixway_classification', 'ixway_ask')
             """
           )

    create table(:ask_questions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, references(:users, type: :uuid, on_delete: :nilify_all)
      add :asked_at, :utc_datetime_usec, null: false
      add :question, :text, null: false
      add :model_id, :text
      add :backend_id, :text
      # The `ixway_ask` ledger rows this question made, in order — the join
      # that makes a question's cost the settled cost.
      add :gateway_request_ids, {:array, :text}, null: false, default: []
      add :iterations, :integer, null: false, default: 0
      # [{name, args, ok, row_count, elapsed_ms, result_id, error}]
      add :tool_calls, :map, null: false, default: %{}
      add :answer_text, :text
      add :outcome, :text, null: false
      add :stop_reason, :text
      add :input_tokens, :bigint
      add :output_tokens, :bigint
      add :cost_usd, :decimal
      add :unpriced, :boolean, null: false, default: false
      add :duration_ms, :integer

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:ask_questions, [:asked_at])
    create index(:ask_questions, [:user_id, :asked_at])
  end

  def down do
    drop table(:ask_questions)

    drop constraint(:gateway_requests, :gateway_requests_request_class_known)

    create constraint(:gateway_requests, :gateway_requests_request_class_known,
             check: """
             request_class IS NULL OR request_class IN
               ('subagent', 'compaction', 'utility', 'main', 'ixway_extraction',
                'ixway_classification')
             """
           )
  end
end
