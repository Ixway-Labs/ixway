defmodule Ixway.Repo.Migrations.AddSessionFamily do
  use Ecto.Migration

  # A reissued browser session joins its predecessor's family, so logout can end
  # every token that descends from one sign-in. Existing rows keep a NULL family
  # and behave as before (each is its own session).
  def change do
    alter table(:users_tokens) do
      add :family_id, :binary_id
    end

    create index(:users_tokens, [:family_id], where: "family_id IS NOT NULL")
  end
end
