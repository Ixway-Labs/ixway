defmodule Ixway.Repo.Migrations.AddCostPartsToRollups do
  @moduledoc """
  Counts the parts of each bucket's priced total that no price declared
  (ADR-0300, `Ixway.Observe.CostParts`), so Spend, People and the overviews
  can label them instead of adding them silently into one number.

  `estimated_rows` and `estimated_cost_usd` count priced requests whose basis
  is `estimated_api_equivalent`. `policy_zero_rows` counts priced requests at
  $0.00 because no price was declared: basis `policy_zero`, or provenance
  `local_default` from before the policy existed.

  Nothing is backfilled here, for the reason `AddRefusedToRollups` gives: the
  writer only starts counting once the release that knows these columns runs,
  so a backfill now could still miss rows settled by the old release
  mid-deploy. Buckets written before that read zero, so their estimates read
  as declared spend, until the rollups are rebuilt (Settings → Operations →
  Rebuild rollups, or `mix ixway.rollups.rebuild`). The rollup conservation
  check in `mix ixway.audit` reports the gap until then.
  """

  use Ecto.Migration

  def change do
    for table <- [:ledger_rollups, :spend_rollups] do
      alter table(table) do
        add :estimated_rows, :bigint, null: false, default: 0
        add :estimated_cost_usd, :numeric, null: false, default: 0
        add :policy_zero_rows, :bigint, null: false, default: 0
      end
    end
  end
end
