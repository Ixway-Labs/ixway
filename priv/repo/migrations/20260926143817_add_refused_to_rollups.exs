defmodule Ixway.Repo.Migrations.AddRefusedToRollups do
  @moduledoc """
  Counts policy refusals beside errors in both hour-bucket rollups.

  A key refused for its rate limit or budget is recorded with status
  `gateway_error`, the same token a gateway fault stores, so `errors` counts
  both. `refused` is the subset the gateway refused by its own policy
  (`Ixway.Gateway.Refusal.refused?/2`), which lets Overview say "3 not ok ·
  12 refused by policy" rather than read a burst of rate-limit refusals as a
  failing gateway. `errors` keeps its meaning; the rest is `errors - refused`.

  Nothing is backfilled here. A constant default makes the column a catalog
  change on any supported Postgres, and the writer only starts counting once
  the release that knows the column is running, so a backfill run now could
  still miss refusals settled by the old release mid-deploy. Buckets written
  before that read `refused = 0` — their refusals still count as not ok —
  until the rollups are rebuilt from raw rows (Settings → Operations →
  Rebuild rollups, or `mix ixway.rollups.rebuild`), which the rollup
  conservation check in `mix ixway.audit` reports until it has been done.
  """

  use Ecto.Migration

  def change do
    alter table(:ledger_rollups) do
      add :refused, :bigint, null: false, default: 0
    end

    alter table(:spend_rollups) do
      add :refused, :bigint, null: false, default: 0
    end
  end
end
