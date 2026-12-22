defmodule Ixway.Repo.Migrations.IndexPrefixLookups do
  @moduledoc """
  The indexes the observation plane's lineage lookups need at scale, built
  without blocking inserts into the request-path ledger.

    * `gateway_requests (virtual_key_id, visible_sequence_hash, requested_at)`
      — the exact prefix-parent probe. `requested_at` is in the index so the
      probe's idle-window predicate is answered by the same scan: without it
      the planner ANDed in the `requested_at` index and read every row of the
      window (0.6 ms against 5 ms, measured).
    * `gateway_requests (virtual_key_id, first_block_hash, requested_at)` for
      rows **without** a sequence hash only — the legacy scan's partition, so
      that scan touches rows settled before the hash existed and never walks
      the window of new ones. New rows never enter it.
    * `request_blocks (block_hash)` for **output** rows only — the content
      bridge matches a replayed reply against earlier responses, and probing
      the all-directions index returned every input row carrying a shared
      block, which is every request ever stored for a harness's tool
      definitions (`Ixway.Observe.ContentBridge`, 83% of Postgres time in a
      load test).

  And it drops `request_blocks (gateway_request_id, direction)`: the primary
  key `(gateway_request_id, direction, position)` already serves every query
  that index could, so it was write cost on the hottest table for nothing.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create_if_not_exists index(
                           :gateway_requests,
                           [:virtual_key_id, :visible_sequence_hash, :requested_at],
                           where: "visible_sequence_hash IS NOT NULL",
                           name: :gateway_requests_visible_sequence_hash_index,
                           concurrently: true
                         )

    create_if_not_exists index(
                           :gateway_requests,
                           [:virtual_key_id, :first_block_hash, :requested_at],
                           where:
                             "visible_sequence_hash IS NULL AND first_block_hash IS NOT NULL",
                           name: :gateway_requests_legacy_prefix_candidates_index,
                           concurrently: true
                         )

    create_if_not_exists index(:request_blocks, [:block_hash],
                           where: "direction = 'output'",
                           name: :request_blocks_output_block_hash_index,
                           concurrently: true
                         )

    drop_if_exists index(:request_blocks, [:gateway_request_id, :direction], concurrently: true)
  end

  def down do
    create_if_not_exists index(:request_blocks, [:gateway_request_id, :direction],
                           concurrently: true
                         )

    drop_if_exists index(:request_blocks, [:block_hash],
                     name: :request_blocks_output_block_hash_index,
                     concurrently: true
                   )

    drop_if_exists index(:gateway_requests, [:virtual_key_id, :first_block_hash, :requested_at],
                     name: :gateway_requests_legacy_prefix_candidates_index,
                     concurrently: true
                   )

    drop_if_exists index(
                     :gateway_requests,
                     [:virtual_key_id, :visible_sequence_hash, :requested_at],
                     name: :gateway_requests_visible_sequence_hash_index,
                     concurrently: true
                   )
  end
end
