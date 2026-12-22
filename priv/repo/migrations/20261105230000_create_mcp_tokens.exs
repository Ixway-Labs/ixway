defmodule Ixway.Repo.Migrations.CreateMcpTokens do
  use Ecto.Migration

  # ADR-0281 decision 3: a personal control-MCP token, bound to the person who
  # issued it, stored only as a SHA-256 hash, always expiring and revocable.
  def up do
    create table(:mcp_tokens, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :restrict), null: false
      add :name, :text, null: false
      add :token_hash, :binary, null: false
      add :scopes, {:array, :text}, null: false
      add :project_ids, {:array, :binary_id}, null: false, default: []
      add :all_projects, :boolean, null: false, default: false
      add :status, :text, null: false, default: "active"
      add :expires_at, :utc_datetime, null: false
      add :revision, :bigint, null: false, default: 1
      add :last_used_at, :utc_datetime
      add :revoked_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:mcp_tokens, [:token_hash])
    create index(:mcp_tokens, [:user_id, :status])

    create constraint(:mcp_tokens, :mcp_token_status_valid,
             check: "status IN ('active', 'revoked')"
           )

    create constraint(:mcp_tokens, :mcp_token_revoked_at_consistent,
             check: "(status = 'revoked') = (revoked_at IS NOT NULL)"
           )

    create constraint(:mcp_tokens, :mcp_token_revision_positive, check: "revision > 0")

    create constraint(:mcp_tokens, :mcp_token_hash_valid, check: "octet_length(token_hash) = 32")

    create constraint(:mcp_tokens, :mcp_token_expiry_finite, check: "isfinite(expires_at)")
    create constraint(:mcp_tokens, :mcp_token_scopes_present, check: "cardinality(scopes) > 0")

    create constraint(:mcp_tokens, :mcp_token_projects_present,
             check: "all_projects OR cardinality(project_ids) > 0"
           )

    execute("""
    CREATE FUNCTION ixway_protect_mcp_token() RETURNS trigger AS $$
    BEGIN
      IF NEW.user_id IS DISTINCT FROM OLD.user_id OR
         NEW.token_hash IS DISTINCT FROM OLD.token_hash THEN
        RAISE EXCEPTION 'An MCP token''s holder and hash are immutable; revoke and issue a replacement'
          USING ERRCODE = '23514';
      END IF;
      IF OLD.status = 'revoked' AND NEW.status IS DISTINCT FROM 'revoked' THEN
        RAISE EXCEPTION 'A revoked MCP token cannot be reactivated' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER mcp_tokens_protect BEFORE UPDATE ON mcp_tokens
    FOR EACH ROW EXECUTE FUNCTION ixway_protect_mcp_token();
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS mcp_tokens_protect ON mcp_tokens")
    execute("DROP FUNCTION IF EXISTS ixway_protect_mcp_token()")
    drop table(:mcp_tokens)
  end
end
