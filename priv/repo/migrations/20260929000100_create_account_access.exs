defmodule Ixway.Repo.Migrations.CreateAccountAccess do
  use Ecto.Migration

  def up do
    # Refuse legacy attribution corruption before admitting any authorization
    # schema changes. Later same-project foreign keys must not strand an
    # upgrade after the account/admission migrations have already committed.
    execute """
    DO $$ BEGIN
      IF EXISTS (
        SELECT 1 FROM org_units u JOIN org_units parent ON parent.id = u.parent_id
          WHERE u.project_id IS DISTINCT FROM parent.project_id
        UNION ALL
        SELECT 1 FROM principals p JOIN principals owner ON owner.id = p.owner_principal_id
          WHERE p.project_id IS DISTINCT FROM owner.project_id
             OR p.kind NOT IN ('agent', 'service') OR p.owner_principal_id = p.id
        UNION ALL
        SELECT 1 FROM memberships m
          JOIN principals p ON p.id = m.principal_id
          JOIN org_units u ON u.id = m.org_unit_id
          WHERE p.project_id IS DISTINCT FROM u.project_id
      ) THEN
        RAISE EXCEPTION 'Authorization upgrade refused: repair invalid organization relationships before migration'
          USING ERRCODE = '23514';
      END IF;
    END $$;
    """

    alter table(:users) do
      add :status, :string, null: false, default: "pending"
      add :role, :string, null: false, default: "member"
      add :access_version, :bigint, null: false, default: 1
      add :self_content, :boolean, null: false, default: false
      add :people_read, :boolean, null: false, default: false
      add :content_read, :boolean, null: false, default: false
      add :export_aggregate, :boolean, null: false, default: false
      add :export_content, :boolean, null: false, default: false
      add :totp_secret, :binary
      add :totp_last_step, :bigint
    end

    create constraint(:users, :users_access_status,
             check: "status IN ('pending', 'active', 'suspended', 'closed')"
           )

    create constraint(:users, :users_access_role,
             check: "role IN ('owner', 'operator', 'project_admin', 'analyst', 'member')"
           )

    alter table(:users_tokens) do
      add :mfa_verified_at, :utc_datetime
    end

    create table(:account_access_grants, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :project_id, references(:projects, type: :binary_id, on_delete: :restrict), null: false
      add :role, :string, null: false, default: "member"
      add :people_read, :boolean, null: false, default: false
      add :content_read, :boolean, null: false, default: false
      add :export_aggregate, :boolean, null: false, default: false
      add :export_content, :boolean, null: false, default: false
      add :expires_at, :utc_datetime
      add :lock_version, :bigint, null: false, default: 1
      timestamps(type: :utc_datetime)
    end

    create unique_index(:account_access_grants, [:user_id, :project_id])

    create constraint(:account_access_grants, :account_access_grants_role,
             check: "role IN ('project_admin', 'analyst', 'member')"
           )

    create table(:account_invitations, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :email, :citext, null: false
      add :token_hash, :binary, null: false
      add :inviter_id, references(:users, type: :binary_id, on_delete: :restrict), null: false
      add :project_id, references(:projects, type: :binary_id, on_delete: :restrict)
      add :role, :string, null: false, default: "member"
      add :grants, :map, null: false, default: %{}
      add :expires_at, :utc_datetime, null: false
      add :accepted_at, :utc_datetime
      add :revoked_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:account_invitations, [:token_hash])
    create index(:account_invitations, [:inviter_id])

    alter table(:users) do
      add :invitation_id, references(:account_invitations, type: :binary_id, on_delete: :restrict)
    end

    create table(:account_access_audits, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :actor_type, :string, null: false
      add :actor_id, :binary_id
      add :action, :string, null: false
      add :resource_id, :string
      add :outcome, :string, null: false
      add :access_version, :bigint
      add :metadata, :map, null: false, default: %{}
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:account_access_audits, [:actor_id, :inserted_at])

    create unique_index(:account_access_audits, [:action],
             name: :account_owner_bootstrap_once,
             where: "action = 'owner.bootstrap' AND outcome = 'allowed'"
           )

    create table(:account_auth_attempts, primary_key: false) do
      add :key, :binary, primary_key: true
      add :attempts, :integer, null: false
      add :expires_at, :utc_datetime, null: false
    end

    create index(:account_auth_attempts, [:expires_at])
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade account authority, grants and mfa records. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
