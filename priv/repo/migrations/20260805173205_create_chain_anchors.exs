defmodule Ixway.Repo.Migrations.CreateChainAnchors do
  use Ecto.Migration

  # Chain-aware ledger retention. Pruning old `gateway_requests` rows would
  # otherwise leave every chain starting mid-air: the first retained row's
  # `prev_row_hash` points at a row that no longer exists, and the audit
  # could not tell deliberate retention from deletion-shaped tampering — the
  # one distinction the chain exists to make.
  #
  # An anchor records the LAST PRUNED row's position and hash, written BEFORE
  # any row is deleted. `Ixway.Observe.Chain.verify/1` then accepts a chain
  # whose first retained row links to the anchor, and still fails loudly on any
  # gap the anchor does not cover.
  #
  # `chain_id` is the primary key: a chain has at most one anchor, and it only
  # ever advances (enforced by the upsert in `Ixway.Observe.Retention`).
  def change do
    create table(:chain_anchors, primary_key: false) do
      add :chain_id, :string, primary_key: true
      add :anchor_seq, :bigint, null: false
      add :anchor_row_hash, :binary, null: false
      add :pruned_at, :utc_datetime_usec, null: false
    end
  end
end
