defmodule Ixway.Repo.Migrations.IndexProviderLatencyWindow do
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create index(:gateway_requests, [:completed_at],
             name: :gateway_requests_provider_latency_window,
             where: "upstream_started_at IS NOT NULL AND backend_id IS NOT NULL",
             concurrently: true
           )
  end
end
