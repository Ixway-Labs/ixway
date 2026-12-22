defmodule Ixway.Repo.Migrations.IndexCodeModeExecuteSpans do
  @moduledoc """
  Finds a Codex code-mode program's `code_mode.grpc.execute` span by its
  `execution.id`.

  Codex 0.169 runs a program's tool calls under a `code_mode.grpc.callback`
  span that starts a new trace. Only the shared `execution.id` ties it back
  to the program's span, so `Ixway.Observe.ToolOutcomes` looks it up there.
  Partial: one entry per program, nothing for every other span.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:app_spans, ["project_id", "(attributes->>'execution.id')"],
             name: :app_spans_code_mode_execution_index,
             where: "name = 'code_mode.grpc.execute'",
             concurrently: true
           )
  end
end
