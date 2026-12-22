defmodule Ixway.Repo.Migrations.AddManagedOwnership do
  use Ecto.Migration

  def up do
    create table(:managed_ownership_state, primary_key: false) do
      add :installation_id, references(:installation_identity, column: :id, type: :binary_id),
        primary_key: true

      add :revision, :bigint, null: false
      add :projection_hash, :binary, null: false
    end

    create constraint(:managed_ownership_state, :managed_ownership_bounds,
             check: "revision > 0 AND octet_length(projection_hash) = 32"
           )

    create table(:managed_owner_grants, primary_key: false) do
      add :grant_id, :binary_id, primary_key: true

      add :directory_id,
          references(:external_identities,
            column: :directory_id,
            type: :text,
            on_delete: :restrict
          ),
          null: false

      add :membership_generation, :bigint, null: false
      add :first_revision, :bigint, null: false
      add :revoked, :boolean, null: false, default: false
    end

    create constraint(:managed_owner_grants, :managed_owner_grant_bounds,
             check: "membership_generation > 0 AND first_revision > 0"
           )

    create index(:managed_owner_grants, [:directory_id], where: "NOT revoked")

    execute """
    CREATE FUNCTION ixway_guard_owner_grant() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'owner grant tombstones cannot be deleted';
      END IF;
      IF ROW(NEW.grant_id,NEW.directory_id,NEW.membership_generation,NEW.first_revision)
           IS DISTINCT FROM ROW(OLD.grant_id,OLD.directory_id,OLD.membership_generation,OLD.first_revision)
         OR (OLD.revoked AND NOT NEW.revoked) THEN
        RAISE EXCEPTION 'owner grant binding and revocation are permanent';
      END IF;
      RETURN NEW;
    END $$;
    """

    execute """
    CREATE TRIGGER owner_grant_guard BEFORE UPDATE OR DELETE ON managed_owner_grants
      FOR EACH ROW EXECUTE FUNCTION ixway_guard_owner_grant();
    """
  end

  def down,
    do: raise("Managed owner grants require forward repair or coherent restore")
end
