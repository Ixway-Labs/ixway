defmodule Ixway.Repo.Migrations.AllowNonexpiringPlatformApiKeys do
  use Ecto.Migration

  def up do
    # The existing isfinite(expires_at) constraint still rejects infinity.
    # NULL denotes the explicit "Never expire" policy, not an infinite timestamp.
    execute("ALTER TABLE automation_identities ALTER COLUMN expires_at DROP NOT NULL")
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade platform key lifetime while nonexpiring credentials may exist. " <>
            "Use forward repair or restore a premigration database."
  end
end
