defmodule Ixway.Repo.Migrations.AddSessionHarnessSource do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :harness_source, :text
    end
  end
end
