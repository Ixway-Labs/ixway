defmodule Ixway.Repo.Migrations.AddMissingForeignKeyIndexes do
  @moduledoc """
  Indexes the *referencing* side of every foreign key that lacked one.

  Ecto's `references/2` creates the constraint, never an index on the column
  holding it. Postgres needs that index on the referencing side to answer the
  question every delete of a referenced row asks — "which rows point at this
  one?" — for both `ON DELETE` actions and plain constraint enforcement.
  Without it that question is a sequential scan of the referencing table, once
  per deleted row. Four such columns had accumulated here, and all four sit on
  paths the derive pipeline walks constantly.

  ## What this cost

  `token_attributions.superseded_by` was the expensive one.
  `Attribute.attribute/1` clears a request's prior rows on *every* derive
  (`DELETE FROM token_attributions WHERE gateway_request_id = $1`), so the
  scan landed once per delete on the derive path. Measured on a database of
  868,646 attributions: each delete took 3-9s, `pg_stat_user_tables` reported
  2,103,280 sequential scans having read 1.81 *trillion* tuples, and derive
  workers blew the 15s connection checkout often enough that discards
  outpaced completions (489/hr against 415/hr). Adding more workers made it
  worse rather than better — each one was another concurrent 320MB scan
  competing for the same buffers — which is why turning the `:derive` queue
  *down* to 3 had previously looked like the fix. With the index the same
  queue at the same concurrency ran ~405 completions/*minute* with a ~1%
  discard rate: the seq-scan counter went to zero and throughput rose ~58x.

  `tool_calls.use_message_id` and `tool_calls.result_message_id` are the same
  defect one table over, on the session-reset path: clearing a session deletes
  its `messages`, and each deleted message scanned `tool_calls` twice.
  10,924 live rows had taken 264,569 sequential scans reading 561M tuples
  against only 89,952 index scans. `messages.first_request_id` is scanned the
  same way whenever a `gateway_requests` row is deleted (retention sweep).

  ## Partial for one, plain for three

  `superseded_by` is non-NULL only where L2 pinning has superseded an estimate
  (`mix ixway.enrich`) — zero rows in that database and a small minority in
  general — so a plain index would store ~868k NULLs to answer a question that
  only ever concerns the non-NULL ones. The referential-action trigger probes
  `$1 = superseded_by`, and `=` is strict, so the planner can prove the query
  implies `superseded_by IS NOT NULL` and use the partial index. Verified
  against Postgres 17 with `EXPLAIN` on the exact SQL the trigger emits
  (`SELECT 1 FROM ONLY token_attributions x WHERE $1 OPERATOR(pg_catalog.=)
  superseded_by FOR KEY SHARE OF x`), which chooses `Index Scan using
  token_attributions_superseded_by_index` rather than `Seq Scan`.

  The other three columns are 100% non-NULL, so a predicate would exclude
  nothing and only risk the planner failing to prove the implication.

  Plain `create index`, not `concurrently`, to keep the migration
  transactional: these build in milliseconds at this scale, and a deployment
  large enough to care can pause `:derive` across the upgrade.
  """

  use Ecto.Migration

  def change do
    create index(:token_attributions, [:superseded_by], where: "superseded_by IS NOT NULL")
    create index(:messages, [:first_request_id])
    create index(:tool_calls, [:use_message_id])
    create index(:tool_calls, [:result_message_id])
  end
end
