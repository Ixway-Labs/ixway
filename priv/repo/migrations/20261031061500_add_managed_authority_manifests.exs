defmodule Ixway.Repo.Migrations.AddManagedAuthorityManifests do
  use Ecto.Migration

  def change do
    create table(:managed_authority_manifests, primary_key: false) do
      add :installation_id, :uuid, primary_key: true
      add :manifest_hash, :binary, primary_key: true
      add :authority_epoch, :bigint, null: false
      add :placement_generation, :bigint, null: false
      add :revision, :bigint, null: false
      add :page_count, :integer, null: false
      add :pages, :map, null: false, default: %{}
      add :complete, :boolean, null: false, default: false
      add :inserted_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end

    create constraint(:managed_authority_manifests, :managed_manifest_bounds,
             check:
               "octet_length(manifest_hash)=32 AND authority_epoch>0 AND placement_generation>0 AND revision>0 AND page_count BETWEEN 1 AND 16 AND jsonb_typeof(pages)='object' AND octet_length(pages::text)<=600000"
           )

    create index(:managed_authority_manifests, [:installation_id, :expires_at])
  end
end
