defmodule Ixway.Repo.Migrations.AddOidcAttemptSource do
  use Ecto.Migration

  # Hash of the anonymous client source that started the attempt, so a flood is
  # bounded per source and mostly evicts its own rows. NULL for existing rows.
  def change do
    alter table(:oidc_login_attempts) do
      add :source_key, :binary
    end

    create index(:oidc_login_attempts, [:source_key], where: "source_key IS NOT NULL")
  end
end
