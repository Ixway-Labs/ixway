defmodule Ixway.Repo.Migrations.AddBoundaryToLabeledRequests do
  @moduledoc """
  ADR-0282: a request can anchor two in-memory turn labels — the turn its new
  boundary **closed**, and the turn its final response **finished**. Every
  existing row is a closed-turn anchor, which is the column's default.
  """

  use Ecto.Migration

  def up do
    alter table(:labeled_requests) do
      add :boundary, :text, null: false, default: "closed"
    end

    create constraint(:labeled_requests, :labeled_requests_boundary_known,
             check: "boundary IN ('closed', 'finished')"
           )

    drop unique_index(:labeled_requests, [:gateway_request_id])
    create unique_index(:labeled_requests, [:gateway_request_id, :boundary])
  end

  def down do
    execute "DELETE FROM labeled_requests WHERE boundary = 'finished'"
    drop unique_index(:labeled_requests, [:gateway_request_id, :boundary])
    create unique_index(:labeled_requests, [:gateway_request_id])
    drop constraint(:labeled_requests, :labeled_requests_boundary_known)

    alter table(:labeled_requests) do
      remove :boundary
    end
  end
end
