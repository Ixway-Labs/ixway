defmodule Ixway.Repo.Migrations.StoreBlockSequencesAsSuffixes do
  @moduledoc """
  Stores a request's input blocks as a suffix over an earlier request's
  (ADR-0146).

  `block_sequences` holds one row per request with input blocks: its length,
  the chain of requests whose `request_blocks` rows compose it — itself
  first, each with the position range it supplies — and the two hashes a
  later request finds it by. `request_input_blocks` is the one
  reconstruction every reader of a request's input reads.

  Requests settled before this keep their rows, which are their whole
  sequence, and get a single-member chain from a batched backfill keyed on
  the primary key. Their hashes stay NULL, so they are never a base, and
  their breakpoints stay NULL, so the view reads `cache_control` off their
  rows as before.

  `content_kept` says the request's key let its content be stored. A request
  that may keep content checks the blocks it inherits only when its base
  could not — otherwise a block first seen under a no-capture key would stay
  blank for every later request that inherits it.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @batch 5_000

  def up do
    # Outside a DDL transaction, so a backfill interrupted part way leaves
    # the table behind: every statement is idempotent and the rerun resumes.
    execute("""
    CREATE TABLE IF NOT EXISTS block_sequences (
      gateway_request_id uuid PRIMARY KEY REFERENCES gateway_requests(id) ON DELETE CASCADE,
      len integer NOT NULL,
      base_id uuid,
      base_len integer NOT NULL DEFAULT 0,
      chain_ids uuid[] NOT NULL,
      chain_from integer[] NOT NULL,
      chain_to integer[] NOT NULL,
      sequence_hash bytea,
      preamble_hash bytea,
      preamble_len integer,
      breakpoints jsonb,
      message_count integer,
      content_kept boolean NOT NULL DEFAULT false,
      requested_at timestamp without time zone NOT NULL,
      inserted_at timestamp without time zone NOT NULL
    )
    """)

    # The lookups a settling request makes, ordered by chain length so the
    # shortest of several equal candidates comes first.
    execute("""
    CREATE INDEX IF NOT EXISTS block_sequences_sequence_hash_index
      ON block_sequences (sequence_hash, cardinality(chain_ids))
      WHERE sequence_hash IS NOT NULL
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS block_sequences_preamble_hash_index
      ON block_sequences (preamble_hash, cardinality(chain_ids))
      WHERE preamble_hash IS NOT NULL
    """)

    # The downward edge: ledger pruning materializes the sequences built on
    # a request before deleting it, and the resend count follows it.
    execute("""
    CREATE INDEX IF NOT EXISTS block_sequences_base_id_index
      ON block_sequences (base_id)
      WHERE base_id IS NOT NULL
    """)

    execute("""
    CREATE OR REPLACE VIEW request_input_blocks AS
    SELECT s.gateway_request_id,
           rb.position,
           rb.section,
           rb.message_index,
           rb.block_index,
           rb.block_hash,
           rb.prefix_visible,
           CASE WHEN s.breakpoints IS NULL THEN rb.cache_control
                ELSE s.breakpoints -> rb.position::text
           END AS cache_control
    FROM block_sequences s
    CROSS JOIN LATERAL unnest(s.chain_ids, s.chain_from, s.chain_to) AS c(id, lo, hi)
    JOIN request_blocks rb
      ON rb.gateway_request_id = c.id
     AND rb.direction = 'input'
     AND rb.position >= c.lo
     AND rb.position < c.hi
    """)

    flush()
    backfill(<<0::128>>)
  end

  def down do
    execute("DROP VIEW IF EXISTS request_input_blocks")
    execute("DROP TABLE IF EXISTS block_sequences")
  end

  defp backfill(after_id) do
    %{rows: rows} =
      repo().query!(
        """
        WITH batch AS (
          SELECT id, requested_at FROM gateway_requests
          WHERE id > $1
          ORDER BY id
          LIMIT $2
        ), sequences AS (
          SELECT b.id, b.requested_at, max(rb.position) + 1 AS len
          FROM batch b
          JOIN request_blocks rb ON rb.gateway_request_id = b.id AND rb.direction = 'input'
          GROUP BY b.id, b.requested_at
        ), inserted AS (
          INSERT INTO block_sequences
            (gateway_request_id, len, chain_ids, chain_from, chain_to, requested_at, inserted_at)
          SELECT id, len, ARRAY[id], ARRAY[0], ARRAY[len], requested_at, now() AT TIME ZONE 'UTC'
          FROM sequences
          ON CONFLICT (gateway_request_id) DO NOTHING
          RETURNING gateway_request_id
        )
        SELECT id FROM batch ORDER BY id DESC LIMIT 1
        """,
        [after_id, @batch],
        timeout: :infinity
      )

    case rows do
      [[last]] -> backfill(last)
      [] -> :ok
    end
  end
end
