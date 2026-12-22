defmodule Ixway.Repo.Migrations.LinkPrincipalsToUsers do
  use Ecto.Migration

  # A signed-in account is linked to the human principal it is (ADR-0215).
  # Nullable and unique both ways: a user links to at most one principal
  # (this unique index) and a principal to at most one user (one column).
  # Only a human can carry the link; deleting the user releases it.
  def change do
    alter table(:principals) do
      add :user_id, references(:users, type: :uuid, on_delete: :nilify_all)
    end

    create unique_index(:principals, [:user_id], where: "user_id IS NOT NULL")

    create constraint(:principals, :principals_user_human_check,
             check: "user_id IS NULL OR kind = 'human'"
           )
  end
end
