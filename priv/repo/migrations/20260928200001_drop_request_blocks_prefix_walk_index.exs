defmodule Ixway.Repo.Migrations.DropRequestBlocksPrefixWalkIndex do
  @moduledoc """
  Drops `request_blocks_prefix_walk_idx`.

  It covered `(gateway_request_id, position) INCLUDE (block_hash)` for the
  visible input blocks, so the prefix walk could read a request's sequence
  without touching the heap. Since ADR-0143 that walk runs once per derived
  request — the parent is found by one sequence-hash probe, not by walking
  candidates — and the primary key `(gateway_request_id, direction, position)`
  answers it in the same order from a few adjacent heap pages.

  What it cost was every write. Nearly every block row is a visible input
  block, so the index took an entry for almost every row of the largest,
  hottest table in the database: 119 MB against the primary key's 75 MB in a
  load test, written on the settlement path.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    drop_if_exists index(:request_blocks, [:gateway_request_id, :position],
                     name: :request_blocks_prefix_walk_idx,
                     concurrently: true
                   )
  end

  def down do
    create_if_not_exists index(:request_blocks, [:gateway_request_id, :position],
                           name: :request_blocks_prefix_walk_idx,
                           include: [:block_hash],
                           where: "prefix_visible AND direction = 'input'",
                           concurrently: true
                         )
  end
end
