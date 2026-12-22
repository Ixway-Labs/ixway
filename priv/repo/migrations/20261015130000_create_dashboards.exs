defmodule Ixway.Repo.Migrations.CreateDashboards do
  use Ecto.Migration

  def change do
    create table(:dashboards, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :owner_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :visibility, :string, null: false, default: "personal"
      add :widgets, :map, null: false, default: fragment("'[]'::jsonb")

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:dashboards, :dashboards_visibility_check,
             check: "visibility IN ('personal', 'shared')"
           )

    create constraint(:dashboards, :dashboards_widgets_array_check,
             check: "jsonb_typeof(widgets) = 'array'"
           )

    create unique_index(:dashboards, [:owner_id, :name])
    create index(:dashboards, [:visibility], where: "visibility = 'shared'")
  end
end
