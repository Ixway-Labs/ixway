defmodule Ixway.Repo.Migrations.DropContentBlockForeignKeys do
  @moduledoc """
  Drops the five foreign keys into `content_blocks` (ADR-0146).

  Each one probed `content_blocks` and took a KEY SHARE lock on the block's
  row for every `request_blocks`, `message_blocks`, `token_attributions` and
  `tool_calls` insert — on the busiest rows in the table, since a harness's
  tool definitions are referenced by every request it sends. What they
  protected was one race: the unreferenced-block sweep deleting a block a
  writer had just seen exist. A storage transaction now holds a shared
  advisory lock that the sweep takes exclusively, and `mix ixway.audit`
  samples recent references for a block that is missing.

  `down` restores them `NOT VALID`, so rolling back does not fail on a
  reference the audit would already have reported.
  """

  use Ecto.Migration

  @keys [
    {"request_blocks", "request_blocks_block_hash_fkey", "block_hash"},
    {"message_blocks", "message_blocks_block_hash_fkey", "block_hash"},
    {"token_attributions", "token_attributions_block_hash_fkey", "block_hash"},
    {"tool_calls", "tool_calls_use_block_hash_fkey", "use_block_hash"},
    {"tool_calls", "tool_calls_result_block_hash_fkey", "result_block_hash"}
  ]

  def up do
    for {table, name, _column} <- @keys do
      execute("ALTER TABLE #{table} DROP CONSTRAINT IF EXISTS #{name}")
    end
  end

  def down do
    for {table, name, column} <- @keys do
      execute("""
      ALTER TABLE #{table}
        ADD CONSTRAINT #{name} FOREIGN KEY (#{column}) REFERENCES content_blocks(hash) NOT VALID
      """)
    end
  end
end
