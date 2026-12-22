defmodule Ixway.Repo.Migrations.AddPinnedToSavedQueries do
  @moduledoc "A saved query pinned to the overview as a panel (ADR-0068 §4.3)."

  use Ecto.Migration

  def change do
    alter table(:saved_queries) do
      add :pinned, :boolean, null: false, default: false
    end

    create index(:saved_queries, [:pinned], where: "pinned")
  end
end
