defmodule Ixway.Repo.Migrations.AddInferenceKeyExpiryPolicyClock do
  use Ecto.Migration

  def up do
    alter table(:virtual_keys) do
      add :expiry_policy_started_at, :utc_datetime
    end

    create constraint(:virtual_keys, :virtual_keys_expiry_policy_clock_check,
             check:
               "expiry_policy_started_at IS NULL OR (isfinite(expiry_policy_started_at) AND expiry_policy_started_at >= inserted_at AND expiry_policy_started_at <= updated_at)"
           )

    execute """
    CREATE FUNCTION virtual_keys_guard_expiry_policy_clock() RETURNS trigger AS $$
    BEGIN
      IF NEW.expiry_policy_started_at IS DISTINCT FROM OLD.expiry_policy_started_at
         AND (OLD.expires_at IS NOT NULL OR NEW.expires_at IS NULL OR NEW.expiry_policy_started_at IS NULL) THEN
        RAISE EXCEPTION 'credential expiry policy clock changes only when setting an expiry on a nonexpiring key' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """

    execute """
    CREATE TRIGGER virtual_keys_expiry_policy_clock
    BEFORE UPDATE ON virtual_keys
    FOR EACH ROW EXECUTE FUNCTION virtual_keys_guard_expiry_policy_clock();
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade inference expiry policy clocks without changing credential lifetimes. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
