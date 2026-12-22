defmodule Ixway.Routing.Intelligence.Admission do
  @moduledoc "Cluster-wide single-attempt reservations. Uncertain effects keep their reservation."
  import Ecto.Query
  alias Ixway.Gateway.Qualification.DecisionCompute
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.{Billing, Config, Judgment}

  @doc "Checks age and sampling for live requests. Offline evaluation bypasses these two checks."
  @spec eligible(map(), map(), String.t(), String.t()) :: :ok | {:error, atom()}
  def eligible(_request, _profile, _hash, "offline"), do: :ok

  def eligible(request, profile, hash, "live") do
    age =
      DateTime.diff(
        DateTime.utc_now(),
        request.completed_at || request.requested_at,
        :millisecond
      )

    cond do
      age > profile["max_queue_age_ms"] ->
        {:error, :expired_work}

      not sampled_in?(request.virtual_key_id, request.session_id, hash, profile) ->
        {:error, :sampled_out}

      true ->
        :ok
    end
  end

  @doc """
  The profile's deterministic sample: pure, so a blocking task judge on the
  request path (ADR-0287) samples exactly the asks a deferred one would.
  """
  @spec sampled_in?(key_id :: term(), session :: term(), hash :: String.t(), profile :: map()) ::
          boolean()
  def sampled_in?(key_id, session, hash, profile) do
    <<bucket::unsigned-32, _::binary>> =
      :crypto.hash(:sha256, Config.fingerprint({key_id, session, hash}))

    bucket / 4_294_967_296 < profile["sample_rate"]
  end

  @doc "Checks decision compute and reserves capacity for one claimed judgment."
  @spec reserve(Judgment.t(), map()) :: :ok | {:error, atom()}
  def reserve(claim, profile) do
    with :ok <- DecisionCompute.check(profile), do: reserve_available(claim, profile)
  end

  defp reserve_available(claim, profile) do
    Repo.transaction(fn ->
      # Hashtext collisions only serialize unrelated profiles; they cannot
      # admit extra calls. The lock is released before any provider I/O.
      Repo.query!("SELECT pg_advisory_xact_lock(81474, hashtext($1))", [claim.profile])
      now = DateTime.utc_now()
      minute = DateTime.add(now, -60, :second)
      day = DateTime.new!(DateTime.to_date(now), ~T[00:00:00], "Etc/UTC")

      pending =
        Repo.aggregate(
          from(j in Judgment,
            where:
              j.profile == ^claim.profile and j.verdict == "pending" and
                not is_nil(j.attempted_at)
          ),
          :count
        )

      recent =
        Repo.all(
          from j in Judgment,
            where: j.profile == ^claim.profile and j.attempted_at >= ^minute,
            select: %{verdict: j.verdict, attempted_at: j.attempted_at}
        )

      spent =
        Repo.one(
          from j in Judgment,
            where: j.profile == ^claim.profile and j.attempted_at >= ^day,
            select: coalesce(sum(j.reserved_usd), 0)
        )

      reserve = Decimal.new(profile["reservation_usd"])
      failures = Enum.count(recent, &(&1.verdict == "error"))

      reason = decline(pending, length(recent), failures, spent, reserve, profile)

      if reason, do: Repo.rollback(reason)

      {1, _} =
        Repo.update_all(from(j in Judgment, where: j.id == ^claim.id and is_nil(j.attempted_at)),
          set: [attempted_at: now, reserved_usd: reserve]
        )

      :ok
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp decline(pending, recent, failures, spent, reserve, profile) do
    cond do
      pending >= profile["max_concurrent"] ->
        :concurrency_limit

      recent >= profile["calls_per_minute"] ->
        :rate_limit

      failures >= profile["failure_limit"] ->
        :circuit_open

      Decimal.compare(Decimal.add(spent, reserve), Decimal.new(profile["daily_budget_usd"])) ==
          :gt ->
        :judge_budget

      true ->
        nil
    end
  end

  @doc "Returns a replacement reservation only when the completed evaluation can be priced."
  @spec settled_reservation(tuple(), map()) :: map()
  def settled_reservation({:ok, response}, profile) do
    charge =
      Billing.cost(Billing.normalize_usage(response["usage"]), %{"rates" => profile["rates"]})

    if charge.unpriced, do: %{}, else: %{reserved_usd: charge.cost_usd}
  end

  def settled_reservation(_, _), do: %{}

  @doc "Summarizes outstanding judgments and recent errors for a profile."
  @spec health(String.t()) :: map()
  def health(profile) do
    now = DateTime.utc_now()
    minute = DateTime.add(now, -60, :second)

    rows =
      Repo.all(
        from j in Judgment,
          where:
            j.profile == ^profile and
              (j.attempted_at >= ^minute or
                 (j.verdict == "pending" and not is_nil(j.attempted_at))),
          limit: 1001
      )

    %{
      pending: Enum.count(rows, &(&1.verdict == "pending")),
      recent_errors: Enum.count(rows, &(&1.verdict == "error")),
      truncated: length(rows) > 1000
    }
  end
end
