defmodule Ixway.Repo.Migrations.IndexOperatorSecretOwner do
  use Ecto.Migration

  def change do
    create index(:operator_secrets, [:updated_by_id])
  end
end
