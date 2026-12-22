defmodule Ixway.Gateway.Budget do
  alias Ixway.Economics.Tariff
  alias Ixway.Economics.Tariffs

  @moduledoc """
  Soft budget enforcement from ETS counters (docs/configure/routing-policy.md).

  Counters hold recorded spend in integer micro-USD per `{key_id, window}`;
  enforcement reads them pre-flight. Peer deltas and periodic reconciliation
  update node-local counters asynchronously. The check reserves no money.
  Reconciliation heals upward within a live window and never replaces pending
  local spend with an older durable total.

  A request is refused when recorded spend plus its pre-flight estimate exceeds
  the limit. The ordinary estimate uses `div(byte_size(body), 4)` for input and
  the supplied output cap, priced from ETS. Missing prices contribute zero to
  the guard; a missing output cap contributes no output estimate. An economic
  decision sums its captured candidate tariff estimates instead of taking the
  ordinary candidate maximum.

  These approximations are not provider-enforced cost bounds. Input estimates
  can undercount, missing meters stay unestimated, and concurrent work or peer
  propagation can overshoot. A zero guard contribution is not a measured zero
  cost: settlement still records missing accounting as UNPRICED. No tokenizer
  or Postgres call runs in the check.

  Windows are calendar-aligned UTC: daily, ISO-week, monthly.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key
  alias Ixway.Observe.Rollups
  alias Ixway.Repo

  @table :ixway_gateway_budget
  @micro 1_000_000

  @doc "The node-local ETS table for recorded spend by key and budget window."
  @spec table() :: atom()
  def table, do: @table

  @typedoc """
  Why a key was refused, with everything a refusal message needs to say so.

  `cause` separates the two answers a client acts on differently: `:reached`
  means recorded spend is already at the limit, so nothing will pass until
  `resets_at`; `:would_exceed` means there is room left, but this request's
  pre-flight estimate is larger than it, so a smaller request may still pass.
  Amounts are integer micro-USD.
  """
  @type refusal :: %{
          key: Key.t(),
          cause: :reached | :would_exceed,
          window: String.t(),
          limit_micro: non_neg_integer(),
          spent_micro: non_neg_integer(),
          estimate_micro: non_neg_integer(),
          resets_at: DateTime.t()
        }

  @doc """
  Pre-flight check against recorded spend plus this request's cost estimate.
  Keys without a budget always pass.

  `estimate_micro` is optional; passing 0 restores the pure recorded-spend
  behaviour. `enforce/2` is the same check with the refusal's detail kept.
  """
  @spec check(Key.t(), estimate_micro :: non_neg_integer()) ::
          :ok | {:error, :budget_exhausted}
  def check(key, estimate_micro \\ 0) do
    case enforce(key, estimate_micro) do
      :ok -> :ok
      {:error, {:budget_exhausted, _refusal}} -> {:error, :budget_exhausted}
    end
  end

  @doc """
  `check/2`, keeping what the refusal needs to explain itself: the key, which
  of the two limits it hit, what has been spent, the estimate, and when the
  window resets.

  The success path does exactly the work `check/2` always did — one ETS read
  and a comparison. The detail is assembled only on a refusal.
  """
  @spec enforce(Key.t(), estimate_micro :: non_neg_integer()) ::
          :ok | {:error, {:budget_exhausted, refusal()}}
  def enforce(key, estimate_micro \\ 0)

  def enforce(%Key{budget_usd: nil}, _estimate_micro), do: :ok

  def enforce(%Key{} = key, estimate_micro) do
    now = DateTime.utc_now()
    spent = spent_micro(key.id, window_key(key.budget_window, now))
    limit = to_micro(key.budget_usd)

    cond do
      spent >= limit ->
        refuse(key, :reached, spent, limit, estimate_micro, now)

      spent + estimate_micro > limit ->
        refuse(key, :would_exceed, spent, limit, estimate_micro, now)

      true ->
        :ok
    end
  end

  defp refuse(key, cause, spent, limit, estimate_micro, now) do
    {:error,
     {:budget_exhausted,
      %{
        key: key,
        cause: cause,
        window: key.budget_window,
        limit_micro: limit,
        spent_micro: spent,
        estimate_micro: estimate_micro,
        resets_at: window_end(key.budget_window, now)
      }}}
  end

  @doc """
  A request's approximate cost in micro-USD, for the pre-flight check.

  Input is `div(byte_size(body), 4)`, permitted for admission estimates and
  forbidden for accounting. Output uses the supplied `max_tokens`; nil adds
  zero output tokens to this estimate, not a bound on provider generation.

  Returns 0 when the model has no price in effect, preserving admission of
  UNPRICED models. This guard contribution is not a measured zero cost.

  No backend is passed to `Pricing.cost/4`: the estimate runs before routing,
  when no backend is known, so amortized on-prem costing structurally cannot
  apply here.
  """
  @spec estimate_micro(
          model :: String.t(),
          raw_body :: binary(),
          max_tokens :: pos_integer() | nil
        ) :: non_neg_integer()
  def estimate_micro(model, raw_body, max_tokens) do
    usage = %{
      "input_tokens" => estimate_input_tokens(raw_body),
      "output_tokens" => max_tokens || 0,
      "input_includes_cached" => false
    }

    case Ixway.Pricing.cost(model, usage, DateTime.utc_now(), nil) do
      %{unpriced: false, cost_usd: %Decimal{} = usd} -> to_micro(usd)
      _unpriced -> 0
    end
  end

  @doc "Pre-flight estimate: maximum ordinary candidate cost, or sum of captured economic tariffs."
  @spec estimate_decision_micro(map(), binary(), pos_integer() | nil) :: non_neg_integer()
  def estimate_decision_micro(
        %{feature_values: %{economics: economics}, candidates: candidates},
        raw_body,
        max_tokens
      ) do
    Enum.reduce(candidates, 0, fn target, total ->
      tariff = economics["tariffs"][Tariffs.key(target)]
      total + tariff_estimate(tariff, raw_body, max_tokens, economics["terms"])
    end)
  end

  def estimate_decision_micro(%{candidates: candidates}, raw_body, max_tokens) do
    candidates
    |> Enum.map(&estimate_micro(&1.model, raw_body, max_tokens))
    |> Enum.max(fn -> 0 end)
  end

  defp tariff_estimate(nil, _, _, _), do: 0

  defp tariff_estimate(tariff, raw_body, max_tokens, terms) do
    case Tariff.estimate(tariff, estimate_input_tokens(raw_body), max_tokens || 0, terms) do
      %{unpriced: false, cost_usd: %Decimal{} = usd} -> to_micro(usd)
      _ -> 0
    end
  end

  @doc "Tokenizer-free byte-length approximation used by hot-path guards and prediction."
  @spec estimate_input_tokens(binary()) :: non_neg_integer()
  def estimate_input_tokens(raw_body) when is_binary(raw_body), do: div(byte_size(raw_body), 4)

  @doc "Adds recorded spend to the local counter. Called by the ingest writer and by remote-delta handlers."
  @spec record_spend(key_id :: binary(), window :: term(), micro_usd :: non_neg_integer()) :: :ok
  def record_spend(_key_id, _window, 0), do: :ok

  def record_spend(key_id, window, micro_usd) when is_integer(micro_usd) and micro_usd > 0 do
    :ets.update_counter(@table, {key_id, window}, micro_usd, {{key_id, window}, 0})
    :ok
  end

  @doc "Reads recorded micro-USD from the local counter, returning zero for an unseen window."
  @spec spent_micro(key_id :: binary(), window :: term()) :: non_neg_integer()
  def spent_micro(key_id, window) do
    case :ets.lookup(@table, {key_id, window}) do
      [{_k, micro}] -> micro
      [] -> 0
    end
  end

  @doc "The counter key for a budget window at a given instant."
  @spec window_key(window :: String.t(), now :: DateTime.t()) :: term()
  def window_key("daily", now), do: {:daily, Date.to_iso8601(DateTime.to_date(now))}

  def window_key("weekly", now) do
    {year, week} = :calendar.iso_week_number(Date.to_erl(DateTime.to_date(now)))
    {:weekly, year, week}
  end

  def window_key("monthly", now) do
    date = DateTime.to_date(now)
    {:monthly, date.year, date.month}
  end

  @doc """
  The durable (text) form of a window key, for the spend rollup table.

  One serialization on purpose: the writer's rollup upserts and `warm/0`'s
  point reads must agree byte-for-byte or every warm falls back to the raw
  scan it exists to avoid.
  """
  @spec window_key_string(window_key :: term()) :: String.t()
  def window_key_string({:daily, iso_date}), do: "daily:" <> iso_date

  def window_key_string({:weekly, year, week}),
    do: "weekly:#{year}-#{String.pad_leading(Integer.to_string(week), 2, "0")}"

  def window_key_string({:monthly, year, month}),
    do: "monthly:#{year}-#{String.pad_leading(Integer.to_string(month), 2, "0")}"

  @doc "The UTC start of the window containing `now` — the rehydration query bound."
  @spec window_start(window :: String.t(), now :: DateTime.t()) :: DateTime.t()
  def window_start("daily", now) do
    now |> DateTime.to_date() |> DateTime.new!(~T[00:00:00], "Etc/UTC")
  end

  def window_start("weekly", now) do
    date = DateTime.to_date(now)
    DateTime.new!(Date.beginning_of_week(date), ~T[00:00:00], "Etc/UTC")
  end

  def window_start("monthly", now) do
    date = DateTime.to_date(now)
    DateTime.new!(Date.new!(date.year, date.month, 1), ~T[00:00:00], "Etc/UTC")
  end

  @doc """
  The UTC instant the window containing `now` ends, which is when a key's
  budget resets: the next midnight, the next ISO-week Monday, or the first of
  the next month.
  """
  @spec window_end(window :: String.t(), now :: DateTime.t()) :: DateTime.t()
  def window_end("daily", now), do: "daily" |> window_start(now) |> DateTime.add(1, :day)
  def window_end("weekly", now), do: "weekly" |> window_start(now) |> DateTime.add(7, :day)

  def window_end("monthly", now) do
    date = DateTime.to_date(now)
    next = date |> Date.end_of_month() |> Date.add(1)
    DateTime.new!(next, ~T[00:00:00], "Etc/UTC")
  end

  @doc """
  Rebuilds the counters for every budgeted key from durable request rows.
  Boot-time and reconcile-sweep only — never the request path.
  """
  @spec warm() :: :ok
  def warm do
    budgeted =
      Repo.all(
        from k in Key, where: k.status in ["active", "qualified"] and not is_nil(k.budget_usd)
      )

    warm(budgeted)
  end

  @doc "Reconciles a supplied authority snapshot, grouping reads by the three calendar windows."
  @spec warm(keys :: [Key.t()]) :: :ok
  def warm(keys) do
    now = DateTime.utc_now()
    budgeted = Enum.reject(keys, &is_nil(&1.budget_usd))

    # A newer window may already have accepted a settlement while the query
    # runs. Expire only older windows; membership is not an expiry signal.
    for {{_id, window} = entry_key, _micro} <- :ets.tab2list(@table), expired?(window, now) do
      :ets.delete(@table, entry_key)
    end

    recorded = recorded_micros(budgeted, now)

    for key <- budgeted do
      window = window_key(key.budget_window, now)
      raise_floor({key.id, window}, Map.fetch!(recorded, key.id))
    end

    :ok
  end

  defp expired?({:daily, _} = window, now), do: window < window_key("daily", now)
  defp expired?({:weekly, _, _} = window, now), do: window < window_key("weekly", now)
  defp expired?({:monthly, _, _} = window, now), do: window < window_key("monthly", now)

  defp raise_floor(bucket, floor) do
    current = :ets.lookup_element(@table, bucket, 2, 0)
    shortfall = max(floor - current, 0)
    # An absolute replacement would absorb spend arriving after this read.
    if shortfall > 0, do: :ets.update_counter(@table, bucket, shortfall, {bucket, 0})
    :ok
  end

  @doc """
  Recorded spend for one key's current window, in micro-USD, read from durable
  rows rather than the ETS counter.

  A point read against the spend rollup, with a raw-window SUM and seed only
  when the rollup has never seen this {key, window}. Reconciliation batches
  those reads and fallbacks by calendar window instead of calling this once
  per key.

  `warm/0` batches the rollup reads and missing-window fallbacks for cache
  reconciliation. `Ixway.Observe.Spend.burndown/1` uses this single-key read
  to report against the declared budget.
  """
  @spec recorded_micro(Key.t(), window :: term(), now :: DateTime.t()) :: non_neg_integer()
  def recorded_micro(%Key{} = key, window, %DateTime{} = now) do
    window_key = window_key_string(window)

    case Rollups.budget_spent_micro(key.id, window_key) do
      {:ok, micro} ->
        micro

      :missing ->
        since = window_start(key.budget_window, now)

        spent =
          Repo.one(
            from r in "gateway_requests",
              where: r.virtual_key_id == type(^key.id, :binary_id) and r.requested_at >= ^since,
              select: sum(r.cost_usd)
          )

        micro = to_micro(spent)
        Rollups.seed_budget_spend(key.id, window_key, micro)
        micro
    end
  end

  defp recorded_micros(keys, now) do
    keys
    |> Enum.group_by(& &1.budget_window)
    |> Enum.reduce(%{}, fn {kind, group}, acc ->
      window = window_key(kind, now)
      serialized = window_key_string(window)
      ids = Enum.map(group, & &1.id)
      rolled = Rollups.budget_spent_many(ids, serialized)
      missing = Enum.reject(ids, &Map.has_key?(rolled, &1))
      fallback = fallback_micros(missing, kind, now)
      seeds = for id <- missing, do: {id, serialized, Map.get(fallback, id, 0)}
      Rollups.seed_budget_spends(seeds)
      Map.merge(acc, Map.merge(Map.new(missing, &{&1, Map.get(fallback, &1, 0)}), rolled))
    end)
  end

  defp fallback_micros([], _kind, _now), do: %{}

  defp fallback_micros(ids, kind, now) do
    since = window_start(kind, now)
    until = window_end(kind, now)

    Repo.all(
      from r in "gateway_requests",
        where: r.virtual_key_id in type(^ids, {:array, :binary_id}),
        where: r.requested_at >= ^since and r.requested_at < ^until,
        group_by: r.virtual_key_id,
        select: {type(r.virtual_key_id, Ecto.UUID), sum(r.cost_usd)}
    )
    |> Map.new(fn {id, usd} -> {id, to_micro(usd)} end)
  end

  @doc "Converts a Decimal USD amount to integer micro-USD."
  @spec to_micro(Decimal.t() | nil) :: non_neg_integer()
  def to_micro(nil), do: 0

  def to_micro(%Decimal{} = usd) do
    usd |> Decimal.mult(@micro) |> Decimal.round(0) |> Decimal.to_integer()
  end
end
