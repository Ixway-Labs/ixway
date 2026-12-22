defmodule Ixway.Repo.Migrations.PersistDerivedSessionProjectProof do
  @moduledoc """
  Capture session project custody when derivation assigns stored occurrences.

  Ambiguity stays permanent across pruning and reingest. Pre-migration sessions
  have no complete-history proof and remain unscoped for restricted readers;
  trusted system dashboards can still read them. Verified assignments from one
  project avoid an extra write. A first unknown or conflicting assignment clears
  scope permanently instead of allowing the surviving subset to claim custody.
  """
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      add :project_id, references(:projects, type: :uuid, on_delete: :restrict)
      add :project_scope_state, :string, null: false, default: "unseen"
    end

    # Retained rows cannot prove that older occurrences were never pruned.
    # New derivations record custody as requests acquire a session, while
    # legacy content remains available to explicit trusted system readers.
    execute "UPDATE sessions SET project_scope_state = 'ambiguous'"

    create constraint(:sessions, :sessions_project_scope_proof,
             check:
               "(project_scope_state = 'verified' AND project_id IS NOT NULL) OR (project_scope_state IN ('unseen', 'ambiguous') AND project_id IS NULL)"
           )

    execute("""
    CREATE FUNCTION ixq_record_session_project() RETURNS trigger AS $$
    BEGIN
      IF NEW.derived_session_id IS NOT NULL THEN
        UPDATE sessions s SET
          project_id = CASE WHEN s.project_scope_state = 'unseen' AND NEW.project_id IS NOT NULL
                            THEN NEW.project_id ELSE NULL END,
          project_scope_state = CASE WHEN s.project_scope_state = 'unseen' AND NEW.project_id IS NOT NULL
                                     THEN 'verified' ELSE 'ambiguous' END
        WHERE s.id = NEW.derived_session_id
          AND (s.project_scope_state = 'unseen' OR
               (s.project_scope_state = 'verified' AND s.project_id IS DISTINCT FROM NEW.project_id));
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """)

    execute("""
    CREATE TRIGGER ixq_record_session_project
    AFTER INSERT OR UPDATE OF derived_session_id, project_id ON gateway_requests
    FOR EACH ROW EXECUTE FUNCTION ixq_record_session_project()
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ixq_session_project(session uuid)
    RETURNS uuid LANGUAGE sql STABLE AS $$
      SELECT CASE WHEN s.project_scope_state = 'verified' THEN s.project_id END
      FROM sessions s WHERE s.id = session
    $$
    """)
  end

  def down do
    raise Ecto.MigrationError,
          "Durable content custody cannot be safely downgraded; restore a pre-migration backup"
  end
end
