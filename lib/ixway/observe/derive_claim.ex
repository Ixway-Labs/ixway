defmodule Ixway.Observe.DeriveClaim do
  @moduledoc """
  Coalesces live derivation of the same request, including work reached
  recursively from a descendant.

  The short-lived claim uses the primary database's clock across BEAMs.
  Its table can be reset after a database crash. The durable Oban job and
  the existing version and row-lock checks still govern committed findings.
  """

  alias Ixway.Metrics
  alias Ixway.Repo

  @lease_seconds 30
  @contention_snooze 1
  @claim_retry_delays [8, 20]

  @doc "Coalesces concurrent derivation attempts for a request and signals when work should be deferred."
  @spec run(request_id :: Ecto.UUID.t(), work :: (-> result)) :: result | :ok | {:snooze, 1}
        when result: var
  def run(request_id, work) do
    request = Ecto.UUID.dump!(request_id)
    owner = Ecto.UUID.bingenerate()

    case claim(request, owner, @claim_retry_delays) do
      "acquired" ->
        try do
          work.()
        after
          release(request, owner)
        end

      "busy" ->
        Metrics.inc("ixway_derive_claims_contended_total")
        {:snooze, @contention_snooze}

      "missing" ->
        :ok
    end
  end

  # A predecessor usually commits within this window. A short retry keeps the
  # descendant's loaded input useful instead of scheduling the whole job again.
  # Each SQL statement releases its checkout before a worker waits.
  defp claim(request, owner, delays) do
    case {acquire(request, owner), delays} do
      {"busy", [delay | rest]} ->
        Process.sleep(delay)
        claim(request, owner, rest)

      {outcome, _delays} ->
        outcome
    end
  end

  defp acquire(request, owner) do
    # The transaction-scoped try-lock serializes attempts to acquire or
    # replace one lease without pinning a backend across derivation.
    %{rows: [[outcome]]} =
      Repo.query!(
        """
        WITH permit AS MATERIALIZED (
          SELECT pg_try_advisory_xact_lock(hashtextextended($1::uuid::text, 52104)) AS ok
        ), candidate AS MATERIALIZED (
          SELECT id FROM gateway_requests WHERE id = $1 AND (SELECT ok FROM permit)
          FOR KEY SHARE
        ), taken AS (
          INSERT INTO derive_claims (request_id, owner, expires_at)
          SELECT id, $2, statement_timestamp() + ($3::integer * interval '1 second')
          FROM candidate
          WHERE NOT EXISTS (
            SELECT FROM derive_claims WHERE request_id = $1 AND expires_at > statement_timestamp()
          )
          ON CONFLICT (request_id) DO UPDATE
            SET owner = excluded.owner, expires_at = excluded.expires_at
            WHERE derive_claims.expires_at <= statement_timestamp()
          RETURNING request_id
        )
        SELECT CASE WHEN EXISTS (SELECT FROM taken) THEN 'acquired'
          WHEN NOT (SELECT ok FROM permit) OR EXISTS (SELECT FROM candidate) THEN 'busy'
          ELSE 'missing' END
        """,
        [request, owner, @lease_seconds]
      )

    outcome
  end

  defp release(request, owner) do
    Repo.query!("DELETE FROM derive_claims WHERE request_id = $1 AND owner = $2", [request, owner])
  end
end
