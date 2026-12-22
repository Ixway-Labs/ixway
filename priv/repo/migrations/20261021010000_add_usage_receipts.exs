defmodule Ixway.Repo.Migrations.AddUsageReceipts do
  use Ecto.Migration

  def up do
    create table(:usage_receipts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :payload, :map, null: false
      add :digest, :binary, null: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :acknowledged_at, :utc_datetime_usec
    end

    create index(:usage_receipts, [:inserted_at, :id], where: "acknowledged_at IS NULL")
    create index(:usage_receipts, [:acknowledged_at], where: "acknowledged_at IS NOT NULL")

    create constraint(:usage_receipts, :usage_receipt_digest_size,
             check: "octet_length(digest)=32"
           )

    # Private providers can persist opaque control documents outside the request
    # path. Core neither interprets these documents nor ships a commercial policy.
    create table(:usage_policy_state, primary_key: false) do
      add :id, :string, primary_key: true
      add :document, :map, null: false
      add :updated_at, :utc_datetime_usec, null: false
    end

    execute """
    CREATE FUNCTION preserve_usage_receipt() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF (NEW.id,NEW.payload,NEW.digest,NEW.inserted_at)
        IS DISTINCT FROM (OLD.id,OLD.payload,OLD.digest,OLD.inserted_at)
        OR (OLD.acknowledged_at IS NOT NULL AND NEW.acknowledged_at IS DISTINCT FROM OLD.acknowledged_at)
      THEN RAISE EXCEPTION 'usage receipts are immutable'; END IF;
      RETURN NEW;
    END $$
    """

    execute "CREATE TRIGGER preserve_usage_receipt BEFORE UPDATE ON usage_receipts FOR EACH ROW EXECUTE FUNCTION preserve_usage_receipt()"
  end

  def down, do: raise("Preserve accepted usage receipts and control state; use a forward repair")
end
