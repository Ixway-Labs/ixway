defmodule Ixway.Org.Backfill do
  @moduledoc """
  The repair path for what the org model derives from history.

  Three idempotent steps, each safe to run again:

  1. `sessions/0` — `sessions.account_uuid`, `device_id`, `asserted_user`
     and `harness` from the **first** request of each session, the same rule `Identity.open/1`
     applies from now on. Every session is rewritten, so a session opened
     before the columns were written and one opened after read the same.
  2. `Ixway.Org.ensure_key_principals/0` — a principal per virtual key —
     and `Ixway.Org.ensure_application_principals/0`, one per application
     name the ledger has seen.
  3. `Ixway.Observe.Spend.rebuild/0` — the rollup, so the `identity`
     dimension exists for history (with the asserted user and application
     components) and `mix ixway.audit`'s conservation checks
     hold over the whole ledger, not just since the migration.

  `mix ixway.org.backfill` runs all three.
  """

  alias Ixway.Observe.{Harness, Spend}
  alias Ixway.Org
  alias Ixway.Repo

  @doc "Runs every step; `skip_rollups: true` leaves the spend rollup alone."
  @spec run(opts :: [skip_rollups: boolean()]) :: %{sessions: non_neg_integer()}
  def run(opts \\ []) do
    sessions = sessions()
    :ok = Org.seed_default_principals()
    unless opts[:skip_rollups], do: :ok = Spend.rebuild()
    %{sessions: sessions}
  end

  @doc "Lifts the opening request's identity (account, device, asserted user, harness) onto every derived session. Returns the row count."
  # The statement is assembled from `Harness.sql/0`, a compile-time constant
  # with no caller-supplied interpolation.
  # sobelow_skip ["SQL.Query"]
  @spec sessions() :: non_neg_integer()
  def sessions do
    %{num_rows: count} =
      Repo.query!("""
      UPDATE sessions AS s
      SET account_uuid = f.account_uuid,
          device_id = f.device_id,
          asserted_user = f.asserted_user,
          harness = f.harness,
          harness_source = f.harness_source,
          updated_at = now()
      FROM (
        SELECT DISTINCT ON (r.derived_session_id)
          r.derived_session_id,
          r.account_uuid,
          r.device_id,
          r.asserted_user,
          #{Harness.sql()} AS harness,
          #{Harness.source_sql()} AS harness_source
        FROM gateway_requests AS r
        WHERE r.derived_session_id IS NOT NULL
        ORDER BY r.derived_session_id, r.requested_at, r.id
      ) AS f
      WHERE s.id = f.derived_session_id
        AND (s.account_uuid IS DISTINCT FROM f.account_uuid
             OR s.device_id IS DISTINCT FROM f.device_id
             OR s.asserted_user IS DISTINCT FROM f.asserted_user
             OR s.harness IS DISTINCT FROM f.harness
             OR s.harness_source IS DISTINCT FROM f.harness_source)
      """)

    count
  end
end
