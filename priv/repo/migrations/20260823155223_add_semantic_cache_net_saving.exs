defmodule Ixway.Repo.Migrations.AddSemanticCacheNetSaving do
  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      add :semantic_cache_net_saving_micro, :bigint
    end
  end
end
