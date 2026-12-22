defmodule Ixway.Repo.Migrations.CreateAccountExportPages do
  use Ecto.Migration

  def change do
    create table(:account_export_pages, primary_key: false) do
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), primary_key: true
      add :page, :integer, primary_key: true
      add :snapshot_id, :uuid, null: false
      add :page_count, :integer, null: false
      add :as_of, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :records, {:array, :map}, null: false
    end

    create index(:account_export_pages, [:expires_at])
  end
end
