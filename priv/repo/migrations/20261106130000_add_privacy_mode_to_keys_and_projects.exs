defmodule Ixway.Repo.Migrations.AddPrivacyModeToKeysAndProjects do
  use Ecto.Migration

  # ADR-0280: privacy mode on a key, or on a project for all its keys. Its
  # traffic stores no bodies and is never labeled. Off by default, so
  # adding the columns changes nothing for existing keys and projects.
  def change do
    alter table(:virtual_keys) do
      add :privacy_mode, :boolean, null: false, default: false
    end

    alter table(:projects) do
      add :privacy_mode, :boolean, null: false, default: false
    end
  end
end
