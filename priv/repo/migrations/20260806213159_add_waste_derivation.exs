defmodule Ixway.Repo.Migrations.AddWasteDerivation do
  @moduledoc """
  Prices token attribution's replay-cost number, per request, at derivation.

  Columns rather than a JSONB `waste` map for the reason `baseline_unpriced`
  is a column: an aggregate has to be able to read these, and a field no
  aggregate reads is a field nobody checks.

  `waste_unpriced` is the unpriced-is-not-zero rule applied to waste: a row
  whose `cost_line_items` were never recorded (every row settled before that
  column existed) has a *known* number of wasted tokens and an *unknown*
  amount of wasted money. Reporting it at $0 would say the waste was free.

  Nothing is backfilled here. These are derived columns, and `mix
  ixway.reingest --stale` is the repair path — the derive version is bumped in
  the same change, so every previously-derived row is already marked stale.
  """

  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      # billed_input = attributable + replay_tokens. The identity is attribution's;
      # storing the right-hand term is what makes it priceable in aggregate
      # without re-joining every attribution row.
      add :replay_tokens, :bigint
      # Replay served from the provider's cache — the cheap kind, the cache
      # doing its job.
      add :replay_cached_usd, :numeric
      # Replay that the cache did *not* cover: re-sent content billed at write
      # or uncached rates, which is what a longer TTL would have avoided.
      add :replay_overpay_usd, :numeric
      # Tool definitions that were shipped and attributed on a request whose
      # response called no tool. Disjoint from replay by construction: these
      # are *attributed* tokens, and replay is exactly what attribution did
      # not claim.
      add :unused_tool_def_tokens, :bigint
      add :unused_tool_def_usd, :numeric
      # Output billed and thrown away. Disjoint from everything above because
      # it is the other direction.
      add :interrupted_output_tokens, :bigint
      add :interrupted_output_usd, :numeric
      add :waste_unpriced, :boolean, null: false, default: false
    end

    # Every waste read is "this window, rows with waste in them".
    create index(:gateway_requests, [:requested_at],
             where: "replay_tokens > 0 OR interrupted_output_tokens > 0",
             name: :gateway_requests_waste_index
           )
  end
end
