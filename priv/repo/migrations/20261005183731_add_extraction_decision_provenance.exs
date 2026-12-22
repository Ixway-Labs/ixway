defmodule Ixway.Repo.Migrations.AddExtractionDecisionProvenance do
  use Ecto.Migration

  def change do
    for name <- [:turn_insights, :session_insights] do
      alter table(name) do
        add :source_digest_hash, :binary
        add :decision, :map, default: %{}, null: false
      end
    end

    execute(
      "ALTER TABLE system_one_judgments DROP CONSTRAINT system_one_source, ADD CONSTRAINT system_one_source CHECK (source IN ('live', 'offline', 'probe', 'extraction'))",
      "ALTER TABLE system_one_judgments DROP CONSTRAINT system_one_source, ADD CONSTRAINT system_one_source CHECK (source IN ('live', 'offline', 'probe'))"
    )

    execute(
      "ALTER TABLE system_one_judgments DROP CONSTRAINT system_one_purpose, ADD CONSTRAINT system_one_purpose CHECK (purpose IN ('task', 'answer', 'extraction_turn', 'extraction_session'))",
      "ALTER TABLE system_one_judgments DROP CONSTRAINT system_one_purpose, ADD CONSTRAINT system_one_purpose CHECK (purpose IN ('task', 'answer'))"
    )
  end
end
