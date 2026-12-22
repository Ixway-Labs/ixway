defmodule Ixway.Repo.Migrations.AddHomeSpaceToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :home_space, :string, null: false, default: "me"
    end

    create constraint(:users, :users_home_space, check: "home_space IN ('me', 'org', 'gateway')")
  end
end
