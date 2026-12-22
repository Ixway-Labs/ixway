defmodule Ixway.Repo.Migrations.AddSidebarModeToUsers do
  use Ecto.Migration

  # "space" | "all". Null means the account has not chosen, and the shell
  # picks a default from the deployment's shape.
  def change do
    alter table(:users) do
      add :sidebar_mode, :string
    end
  end
end
