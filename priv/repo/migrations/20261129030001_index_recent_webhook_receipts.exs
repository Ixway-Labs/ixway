defmodule Ixway.Repo.Migrations.IndexRecentWebhookReceipts do
  use Ecto.Migration

  def change do
    create index(:webhook_deliveries, [:inserted_at, :id])
  end
end
