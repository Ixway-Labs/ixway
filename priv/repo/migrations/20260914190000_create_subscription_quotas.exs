defmodule Ixway.Repo.Migrations.CreateSubscriptionQuotas do
  use Ecto.Migration

  def change do
    create table(:subscription_quotas, primary_key: false) do
      add :backend_id, :text, primary_key: true
      add :identity, :text, null: false, primary_key: true
      add :quota, :map, null: false, default: %{}
      add :observed_at, :bigint, null: false, default: 0
      add :blocked_until, :bigint, null: false, default: 0
    end
  end
end
