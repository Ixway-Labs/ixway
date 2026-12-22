defmodule Ixway.Repo.Migrations.AddFirstLoginWelcome do
  use Ecto.Migration

  def up do
    alter table(:users) do
      add :welcome_pending, :boolean, null: false, default: false
    end

    # Existing confirmed accounts have already entered the installation.
    execute "UPDATE users SET welcome_pending = true WHERE confirmed_at IS NULL"
    execute "ALTER TABLE users ALTER COLUMN welcome_pending SET DEFAULT true"
  end

  def down do
    alter table(:users), do: remove(:welcome_pending)
  end
end
