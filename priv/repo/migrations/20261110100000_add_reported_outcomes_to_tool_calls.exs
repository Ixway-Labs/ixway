defmodule Ixway.Repo.Migrations.AddReportedOutcomesToToolCalls do
  use Ecto.Migration

  # ADR-0286: a direct call's outcome as the harness reported it, beside the
  # one the wire states. `error_source` says which one `is_error` holds:
  # NULL for the wire (or nothing), "telemetry" when the wire said nothing and
  # the report filled it. `reported_error` is the report's own verdict, so a
  # disagreement with the wire stays visible. Nullable and default-free.
  def change do
    alter table(:tool_calls) do
      add :reported_error, :boolean
      add :error_source, :text
    end

    alter table(:tool_call_outcomes) do
      add :tool_call_id, references(:tool_calls, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:tool_call_outcomes, [:tool_call_id], where: "tool_call_id IS NOT NULL")
  end
end
