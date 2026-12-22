defmodule Ixway.Repo.Migrations.ScopeSavedQueriesAndViewerPins do
  use Ecto.Migration

  def up do
    alter table(:saved_queries) do
      add :project_id, references(:projects, type: :uuid, on_delete: :restrict)
    end

    # The old shared bit had no audience. An upgrade cannot infer consent to
    # publish a specification into a project from that global bit.
    execute "UPDATE saved_queries SET shared = false"

    create constraint(:saved_queries, :saved_queries_shared_project_check,
             check: "NOT shared OR project_id IS NOT NULL"
           )

    create table(:saved_query_pins, primary_key: false) do
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), primary_key: true

      add :saved_query_id, references(:saved_queries, type: :uuid, on_delete: :delete_all),
        primary_key: true

      timestamps(type: :utc_datetime_usec)
    end

    execute """
    INSERT INTO saved_query_pins(user_id, saved_query_id, inserted_at, updated_at)
    SELECT owner_id, id, updated_at, updated_at FROM saved_queries
    WHERE pinned AND owner_id IS NOT NULL
    """

    drop index(:saved_queries, [:pinned], where: "pinned")

    alter table(:saved_queries) do
      remove :pinned
    end

    create index(:saved_queries, [:project_id], where: "shared")
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade saved query audiences and viewer pins. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
