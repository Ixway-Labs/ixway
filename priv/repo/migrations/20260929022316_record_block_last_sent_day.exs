defmodule Ixway.Repo.Migrations.RecordBlockLastSentDay do
  @moduledoc """
  Records the day each content block was last sent (ADR-0146).

  `Retention.forget_content/2` asked `request_blocks` whether any request
  since the cutoff carried a block. Once a request stores only its suffix
  (ADR-0146), a block it inherits is stored on the earlier request that first
  carried it, so that question reads the wrong row. The writer now bumps
  `last_sent_on` at most once a day, the way capture chunks keep their date,
  and the sweep reads the column.

  History is backfilled from the rows as they stand — every sequence is still
  whole at this point — in batches keyed on the hash. A block no row
  references keeps the day it was first seen.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @batch 5_000

  def up do
    # A stable default is stored once in the catalog, so this does not
    # rewrite the table, and it is the right answer for every later insert.
    execute("""
    ALTER TABLE content_blocks
      ADD COLUMN IF NOT EXISTS last_sent_on date NOT NULL DEFAULT CURRENT_DATE
    """)

    flush()
    backfill(<<>>)

    execute("""
    CREATE INDEX IF NOT EXISTS content_blocks_last_sent_on_index
      ON content_blocks (last_sent_on)
      WHERE NOT content_omitted
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS content_blocks_last_sent_on_index")
    execute("ALTER TABLE content_blocks DROP COLUMN IF EXISTS last_sent_on")
  end

  defp backfill(after_hash) do
    %{rows: rows} =
      repo().query!(
        """
        WITH batch AS (
          SELECT hash, first_seen_at FROM content_blocks
          WHERE hash > $1
          ORDER BY hash
          LIMIT $2
        ), sent AS (
          SELECT b.hash,
                 coalesce(
                   (SELECT max(g.requested_at)
                    FROM request_blocks rb
                    JOIN gateway_requests g ON g.id = rb.gateway_request_id
                    WHERE rb.block_hash = b.hash),
                   b.first_seen_at
                 )::date AS day
          FROM batch b
        ), updated AS (
          UPDATE content_blocks c SET last_sent_on = s.day
          FROM sent s
          WHERE c.hash = s.hash AND c.last_sent_on IS DISTINCT FROM s.day
          RETURNING c.hash
        )
        SELECT hash FROM batch ORDER BY hash DESC LIMIT 1
        """,
        [after_hash, @batch],
        timeout: :infinity
      )

    case rows do
      [[last]] -> backfill(last)
      [] -> :ok
    end
  end
end
