defmodule Ixway.Repo.Migrations.AddDashboardReadIndexes do
  @moduledoc """
  Indexes for the dashboard's hot read paths.

  The requests page filters by `status` and `backend_id` and always orders by
  `requested_at DESC`; without these two composite indexes every filtered page
  view is a scan of the whole ledger.

  The partial index serves `Ixway.Observe.Ledger.routing/1`'s
  `interesting_only` query, whose predicate is three `jsonb_array_length`
  fragments over `routing_decision`. On a single-backend deployment almost no
  row matches, so the walk backwards over `requested_at` detoasts essentially
  the whole ledger per viewer per second. The predicate below is textually
  identical to the query's fragments (with `?` bound to `routing_decision`) so
  the planner can prove the query implies the index predicate and answer the
  `ORDER BY requested_at DESC LIMIT n` with a backward scan of only the
  matching rows. The query's separate `routing_decision IS NOT NULL` clause is
  deliberately absent here: a NULL `routing_decision` coalesces every fragment
  to `'[]'` and fails all three comparisons, so the OR-tree alone already
  excludes those rows — and an index predicate that is a subset of the query's
  clauses is the easiest implication for the planner to prove.

  Verified against Postgres 17 with `SET enable_seqscan = off` (the table was
  small, so the planner had to be pushed off the seq scan to reveal whether
  the index was *usable* at all): `EXPLAIN` on the exact SQL Ecto emits for
  `routing(interesting_only: true)` chooses `Index Scan Backward using
  gateway_requests_interesting_routing_index`, with only the redundant
  `routing_decision IS NOT NULL` left as a residual filter.

  Plain `create index`, not `concurrently`: the migration stays transactional,
  and the deployments this ships to first have tables small enough that the
  build lock is momentary.
  """

  use Ecto.Migration

  def change do
    create index(:gateway_requests, [:status, :requested_at])
    create index(:gateway_requests, [:backend_id, :requested_at])

    create index(:gateway_requests, [:requested_at],
             name: :gateway_requests_interesting_routing_index,
             where:
               "jsonb_array_length(coalesce(routing_decision->'attempts','[]'::jsonb)) > 1" <>
                 " OR jsonb_array_length(coalesce(routing_decision->'excluded','[]'::jsonb)) > 0" <>
                 " OR jsonb_array_length(coalesce(routing_decision->'candidates','[]'::jsonb)) > 1"
           )
  end
end
