defmodule Ixway.Repo.Migrations.CreateSavedViews do
  use Ecto.Migration

  # ADR-0217: a saved view is a page id and that page's canonical URL params.
  # `visibility` carries the organization audience publishing will use, so
  # publishing needs no migration; for now only `personal` is written. `page`
  # has no check: the set of pages is code, and a removed page's views stay
  # readable.
  def change do
    create table(:saved_views, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :owner_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :name, :string, size: 120, null: false
      add :page, :string, size: 64, null: false
      add :params, :map, null: false, default: fragment("'{}'::jsonb")
      add :visibility, :string, null: false, default: "personal"

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:saved_views, :saved_views_visibility_check,
             check: "visibility IN ('personal', 'organization')"
           )

    create constraint(:saved_views, :saved_views_params_object_check,
             check: "jsonb_typeof(params) = 'object'"
           )

    create unique_index(:saved_views, [:owner_id, :name])
    create index(:saved_views, [:owner_id, :page])
    create index(:saved_views, [:page], where: "visibility = 'organization'")
  end
end
