defmodule Ixway.Repo.Migrations.AddCodexContributorCustody do
  use Ecto.Migration

  def change do
    alter table(:codex_accounts) do
      # Nil means deployment-managed legacy custody, never inferred ownership.
      add :contributor_user_id, references(:users, type: :binary_id, on_delete: :restrict)
      add :withdrawn_at, :utc_datetime_usec
    end

    create index(:codex_accounts, [:contributor_user_id])
  end
end
