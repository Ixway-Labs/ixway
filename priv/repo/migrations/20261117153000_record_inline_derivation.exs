defmodule Ixway.Repo.Migrations.RecordInlineDerivation do
  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      add :inline_derive_version, :integer
    end
  end
end
