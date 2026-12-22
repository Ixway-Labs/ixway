defmodule Ixway.Repo.Migrations.CreateToolCallOutcomes do
  use Ecto.Migration

  # ADR-0286: the outcome of one tool call a harness reported over OTLP logs
  # (Codex's `codex.tool_result`), kept as structure only. No argument text,
  # output or user identity is ever stored; see `Ixway.Execution.OTLPLogs`.
  def change do
    create table(:tool_call_outcomes, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      # Idempotency: one row per reported event, however often it is re-sent.
      add :event_key, :binary, null: false
      add :trace_id, :binary
      add :span_id, :binary
      add :call_id, :text, null: false
      add :tool_name, :text, null: false
      add :conversation_id, :text
      add :seq, :integer
      add :mcp, :boolean, null: false, default: false
      add :success, :boolean
      add :exit_code, :integer
      add :duration_ms, :bigint
      add :output_truncated, :boolean
      add :arguments_sha256, :binary
      # The model's call id of the code-mode program that made this call,
      # read from the span tree once the spans arrive.
      add :parent_call_id, :text

      add :nested_tool_call_id,
          references(:nested_tool_calls, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:tool_call_outcomes, [:project_id, :event_key])
    create index(:tool_call_outcomes, [:project_id, :parent_call_id])

    create index(:tool_call_outcomes, [:project_id, :inserted_at],
             where: "parent_call_id IS NULL",
             name: :tool_call_outcomes_unplaced_index
           )

    create index(:tool_call_outcomes, [:nested_tool_call_id],
             where: "nested_tool_call_id IS NOT NULL"
           )
  end
end
