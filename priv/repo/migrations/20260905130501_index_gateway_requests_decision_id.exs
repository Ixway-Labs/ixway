defmodule Ixway.Repo.Migrations.IndexGatewayRequestsDecisionId do
  @moduledoc """
  Builds the read-side feedback join index without blocking inserts into the
  request-path ledger.

  This is intentionally separate from `CreateRoutingFeedback`: PostgreSQL
  requires a concurrent index outside both the DDL transaction and Ecto's
  table-based migration lock, while table creation retains the ordinary lock
  and transactional rollback in the preceding migration.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create_if_not_exists index(
                           :gateway_requests,
                           ["(routing_decision->>'decision_id')"],
                           where: "routing_decision IS NOT NULL",
                           name: :gateway_requests_decision_id_index,
                           concurrently: true
                         )
  end
end
