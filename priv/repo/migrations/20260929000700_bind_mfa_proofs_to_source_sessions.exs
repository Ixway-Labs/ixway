defmodule Ixway.Repo.Migrations.BindMfaProofsToSourceSessions do
  use Ecto.Migration

  def up do
    alter table(:users_tokens) do
      add :source_session_id, references(:users_tokens, type: :binary_id, on_delete: :delete_all)
    end

    create index(:users_tokens, [:source_session_id])

    # Existing short-lived proofs cannot establish their source or primary
    # authentication. Sessions and pending factor enrollments remain intact.
    execute "DELETE FROM users_tokens WHERE context = 'mfa_proof'"
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade MFA proof source binding. Restore a premigration backup or repair forward."
  end
end
