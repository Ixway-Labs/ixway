defmodule Ixway.Repo.Migrations.AddObserveOnlyToProjects do
  use Ecto.Migration

  # ADR-0271: an observe-only project's keys pass requests through unmodified.
  def change do
    alter table(:projects) do
      add :observe_only, :boolean, null: false, default: false
    end
  end
end
