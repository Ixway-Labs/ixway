defmodule Ixway.Repo.Migrations.RecordThreadsByParent do
  @moduledoc """
  Records a request's thread as its parent's plus what it added (ADR-0144).

  Accretion wrote a request's whole thread into `request_messages` on every
  turn — the conversation again, as rows, ~140 a request in a load test.
  Four columns replace the copy for a thread that extends its parent's:
  `thread_parent_id` (the request whose thread it extends), `thread_len`,
  `serving_turn_id` (the turn its last boundary opened, which is what eight
  readers asked `request_messages` for) and `thread_tail_id` (its last
  message, which is what the next request checks before extending it).

  Requests accreted before this keep their rows, which stay the thread, and
  get the three summary columns backfilled from them — in batches keyed on
  the primary key, so the backfill neither rescans the ledger per batch nor
  holds its rows for one long statement. `thread_parent_id` stays NULL on
  them: a thread with explicit rows is complete in itself.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @batch 5_000

  def up do
    # Outside a DDL transaction, so a backfill interrupted part way leaves
    # the columns behind: the adds are idempotent and the rerun resumes.
    alter table(:gateway_requests) do
      add_if_not_exists :thread_parent_id, :binary_id
      add_if_not_exists :thread_len, :integer
      add_if_not_exists :serving_turn_id, :binary_id
      add_if_not_exists :thread_tail_id, :binary_id
    end

    flush()
    backfill(<<0::128>>)
  end

  def down do
    alter table(:gateway_requests) do
      remove :thread_tail_id
      remove :serving_turn_id
      remove :thread_len
      remove :thread_parent_id
    end
  end

  defp backfill(after_id) do
    %{rows: rows} =
      repo().query!(
        """
        WITH batch AS (
          SELECT id FROM gateway_requests
          WHERE id > $1 AND accreted_at IS NOT NULL
          ORDER BY id
          LIMIT $2
        ), threads AS (
          SELECT b.id,
                 count(rm.message_id) AS len,
                 (array_agg(m.turn_id ORDER BY m.seq DESC) FILTER (WHERE m.turn_boundary))[1] AS serving,
                 (array_agg(rm.message_id ORDER BY rm.position DESC) FILTER (WHERE rm.message_id IS NOT NULL))[1] AS tail
          FROM batch b
          LEFT JOIN request_messages rm ON rm.gateway_request_id = b.id
          LEFT JOIN messages m ON m.id = rm.message_id
          GROUP BY b.id
        ), updated AS (
          UPDATE gateway_requests r
          SET thread_len = t.len, serving_turn_id = t.serving, thread_tail_id = t.tail
          FROM threads t
          WHERE r.id = t.id
          RETURNING r.id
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
