defmodule Ixway.Repo.Migrations.WidenAccessRolesAddUnitGrants do
  use Ecto.Migration

  # ADR-0214 adds three stored roles; ADR-0215 adds unit grants. The role check
  # constraint comes from the authorization migration, so this follows it.
  @old_roles "'owner', 'operator', 'project_admin', 'analyst', 'member'"
  @new_roles "'owner', 'operator', 'project_admin', 'analyst', 'member', 'finance', 'leader', 'security_admin'"

  def up do
    drop constraint(:users, :users_access_role)
    create constraint(:users, :users_access_role, check: "role IN (#{@new_roles})")

    alter table(:users) do
      add :unit_scoped, :boolean, null: false, default: false
    end

    create table(:account_unit_grants, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :org_unit_id, references(:org_units, type: :uuid, on_delete: :delete_all), null: false
      add :expires_at, :utc_datetime
      add :granted_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      timestamps(type: :utc_datetime)
    end

    create unique_index(:account_unit_grants, [:user_id, :org_unit_id])
    create index(:account_unit_grants, [:org_unit_id])
    create index(:account_unit_grants, [:granted_by_id])
  end

  def down do
    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM users WHERE role IN ('finance', 'leader', 'security_admin')) THEN
        RAISE EXCEPTION 'Cannot narrow users_access_role: accounts hold finance, leader or security_admin. Reassign them first.'
          USING ERRCODE = '23514';
      END IF;
    END $$;
    """

    drop table(:account_unit_grants)

    alter table(:users) do
      remove :unit_scoped
    end

    drop constraint(:users, :users_access_role)
    create constraint(:users, :users_access_role, check: "role IN (#{@old_roles})")
  end
end
