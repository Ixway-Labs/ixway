defmodule Ixway.Repo.Migrations.AddRequestBodyShedToGatewayRequests do
  @moduledoc """
  Records that a request's body was shed under observation-queue pressure.

  Past `observe.degrade_queue_envelopes` / `observe.degrade_queue_bytes` the
  producer strips the request body before settlement, so the row keeps its
  usage and cost but walks no blocks. Without a marker that row reads exactly
  like a body shape the walk does not cover, and the audit pointed operators
  at a re-walk that has no stored bytes to read.

  Nullable with no default: rows settled before this column existed are
  unknown, not "not shed", and a backfilled `false` would claim otherwise.
  Settlement writes `true` or `false` from here on. Adding a nullable column
  without a default is a catalog-only change in Postgres.
  """

  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      add :request_body_shed, :boolean
    end
  end
end
