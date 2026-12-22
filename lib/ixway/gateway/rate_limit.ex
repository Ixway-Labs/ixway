defmodule Ixway.Gateway.RateLimit do
  @moduledoc """
  Per-key RPM and TPM soft limits in fixed UTC-minute windows (ADR-0018).

  RPM is admitted with one atomic ETS increment. TPM is settled from provider
  usage off the request path: uncached input, cache writes and output count;
  cache reads do not. Admission refuses once the settled minute reaches its
  limit. Request bytes cannot predict a provider cache hit, so a large cached
  context is never refused on an input/output estimate alone. A request can
  exceed the remaining allowance, and concurrent or delayed settlements can
  overshoot. Unknown usage contributes no measured tokens; this is not a hard
  token reservation or a provider's own rate limit.

  Counters are node-local; delayed peer deltas can add overshoot. Peers learn
  this node's admissions and usage through `Ixway.Gateway.ClusterDeltas`, which
  coalesces them into one broadcast per interval rather than one per request.
  """

  import Ecto.Query

  alias Ixway.Gateway.{ClusterDeltas, Key}
  alias Ixway.Pricing
  alias Ixway.{RateLimiter, Repo}

  @topic "ixway:gateway:rate_limits"

  @doc "Names the ETS table that holds the local limiter's counters."
  @spec table() :: atom()
  def table, do: RateLimiter.table()

  @doc """
  The per-event delta topic older nodes broadcast on. This node publishes
  through `Ixway.Gateway.ClusterDeltas` and only still *applies* what arrives
  here, so a rolling deploy does not drop a peer's usage mid-upgrade.
  """
  @spec topic() :: String.t()
  def topic, do: @topic

  @type dimension :: :rpm | :tpm

  @doc "Checks settled TPM and atomically counts an RPM admission, or returns the limiting dimension."
  @spec check_and_admit(key :: Key.t()) ::
          :ok | {:error, {:rate_limited, Key.t(), dimension(), pos_integer()}}
  def check_and_admit(%Key{rpm_limit: nil, tpm_limit: nil}), do: :ok

  def check_and_admit(%Key{} = key), do: admit_at(key, System.system_time(:second))

  @doc "Checks admission at an explicit UTC instant using the same windows as check_and_admit/1."
  @spec check_and_admit(key :: Key.t(), now :: DateTime.t()) ::
          :ok | {:error, {:rate_limited, Key.t(), dimension(), pos_integer()}}

  def check_and_admit(%Key{rpm_limit: nil, tpm_limit: nil}, _now), do: :ok

  def check_and_admit(%Key{} = key, now) do
    admit_at(key, DateTime.to_unix(now))
  end

  @doc "Read-only refusal before reading or decoding a body; admission still rechecks atomically."
  @spec check(key :: Key.t()) ::
          :ok | {:error, {:rate_limited, Key.t(), dimension(), pos_integer()}}
  def check(%Key{rpm_limit: nil, tpm_limit: nil}), do: :ok

  def check(%Key{} = key) do
    second = System.system_time(:second)
    window = div(second, 60)

    cond do
      key.rpm_limit && count(:rpm, key.id, window) >= key.rpm_limit ->
        {:error, {:rate_limited, key, :rpm, retry_after_second(second)}}

      key.tpm_limit && count(:tpm, key.id, window) >= key.tpm_limit ->
        {:error, {:rate_limited, key, :tpm, retry_after_second(second)}}

      true ->
        :ok
    end
  end

  defp admit_at(key, unix_second) do
    window = div(unix_second, 60)

    case admit_rpm(key, window, unix_second) do
      :ok ->
        case admit_tpm(key, window, unix_second) do
          :ok ->
            announce_admission(key, window)

          error ->
            error
        end

      error ->
        error
    end
  end

  @doc "Adds reported uncached input, cache-write and output tokens to the request's minute."
  @spec record_usage(Key.t() | nil, Pricing.usage() | nil, DateTime.t()) :: :ok
  def record_usage(%Key{tpm_limit: limit} = key, usage, now)
      when is_integer(limit) and is_map(usage) do
    window = window_key(now)
    tokens = total_tokens(usage)
    record_tokens(key.id, window, tokens)
    ClusterDeltas.add(:tpm, key.id, window, tokens)
    :ok
  end

  def record_usage(_key, _usage, _now), do: :ok

  @doc "Adds settled usage to the original admission window and queues the peer delta."
  @spec record_tokens(binary(), integer(), non_neg_integer()) :: :ok
  def record_tokens(_key_id, _window, 0), do: :ok

  def record_tokens(key_id, window, tokens) when is_integer(tokens) and tokens > 0 do
    RateLimiter.add(bucket(:tpm, key_id), window, expiry(window), tokens)
    :ok
  end

  @doc false
  @spec apply_delta(:rpm | :tpm, binary(), integer(), non_neg_integer()) :: :ok
  def apply_delta(:rpm, key_id, window, count) do
    RateLimiter.add(bucket(:rpm, key_id), window, expiry(window), count)
    :ok
  end

  def apply_delta(:tpm, key_id, window, tokens), do: record_tokens(key_id, window, tokens)

  @doc "Reads a key's request and token counts for the supplied UTC minute."
  @spec counters(binary(), integer()) :: %{rpm: non_neg_integer(), tpm: non_neg_integer()}
  def counters(key_id, window) do
    %{rpm: count(:rpm, key_id, window), tpm: count(:tpm, key_id, window)}
  end

  defp bucket(dimension, key_id), do: {:gateway_rate, dimension, key_id}
  defp count(dimension, key_id, window), do: RateLimiter.count(bucket(dimension, key_id), window)
  defp expiry(window), do: (window + 1) * 60_000

  @doc "Converts the admission instant to its UTC minute number."
  @spec window_key(DateTime.t()) :: integer()
  def window_key(now), do: div(DateTime.to_unix(now), 60)

  @doc "Returns seconds until the next minute boundary."
  @spec retry_after(DateTime.t()) :: pos_integer()
  def retry_after(now), do: retry_after_second(DateTime.to_unix(now))

  defp retry_after_second(unix_second), do: 60 - rem(unix_second, 60)

  @doc "Rehydrates the current minute from durable request rows at boot and reconciliation."
  @spec warm() :: :ok
  def warm do
    keys =
      Repo.all(
        from k in Key,
          where:
            k.status in ["active", "qualified"] and
              (not is_nil(k.rpm_limit) or not is_nil(k.tpm_limit))
      )

    warm(keys)
  end

  @doc "Reconciles a supplied authority snapshot with one grouped usage query, independent of key count."
  @spec warm(keys :: [Key.t()]) :: :ok
  def warm(keys) do
    window = div(System.system_time(:second), 60)
    start_at = DateTime.from_unix!(window * 60)
    end_at = DateTime.add(start_at, 60, :second)
    ids = for key <- keys, key.rpm_limit || key.tpm_limit, do: key.id

    if ids != [] do
      rows =
        Repo.all(
          from r in "gateway_requests",
            where: r.virtual_key_id in type(^ids, {:array, :binary_id}),
            where: r.requested_at >= ^start_at and r.requested_at < ^end_at,
            where: fragment("COALESCE(?->>'type', '') <> 'rate_limit_error'", r.error),
            group_by: r.virtual_key_id,
            select:
              {type(r.virtual_key_id, Ecto.UUID), count(r.id),
               type(
                 sum(
                   fragment(
                     """
                     (CASE WHEN COALESCE((?->>'input_includes_cached')::boolean, false)
                       THEN GREATEST(COALESCE((?->>'input_tokens')::bigint, 0)
                         - COALESCE((?->>'cache_read_tokens')::bigint, 0)
                         - COALESCE((?->>'cache_write_tokens')::bigint, 0)
                         - COALESCE((?->>'cache_write_5m_tokens')::bigint, 0)
                         - COALESCE((?->>'cache_write_1h_tokens')::bigint, 0), 0)
                       ELSE COALESCE((?->>'input_tokens')::bigint, 0) END)
                     + COALESCE((?->>'cache_write_tokens')::bigint, 0)
                     + COALESCE((?->>'cache_write_5m_tokens')::bigint, 0)
                     + COALESCE((?->>'cache_write_1h_tokens')::bigint, 0)
                     + COALESCE((?->>'output_tokens')::bigint, 0)
                     """,
                     r.usage,
                     r.usage,
                     r.usage,
                     r.usage,
                     r.usage,
                     r.usage,
                     r.usage,
                     r.usage,
                     r.usage,
                     r.usage,
                     r.usage
                   )
                 ),
                 :integer
               )}
        )

      for {id, rpm, tpm} <- rows do
        RateLimiter.raise_floor(bucket(:rpm, id), window, expiry(window), rpm)
        RateLimiter.raise_floor(bucket(:tpm, id), window, expiry(window), tpm)
      end
    end

    :ok
  end

  defp admit_rpm(%Key{rpm_limit: nil}, _window, _now), do: :ok

  defp admit_rpm(%Key{} = key, window, now) do
    if RateLimiter.reserve(bucket(:rpm, key.id), window, expiry(window), key.rpm_limit) do
      :ok
    else
      {:error, {:rate_limited, key, :rpm, retry_after_second(now)}}
    end
  end

  # Peers count this admission against the key's RPM on the next coalesced
  # flush. A key without an RPM limit has nothing for them to count.
  defp announce_admission(%Key{rpm_limit: nil}, _window), do: :ok
  defp announce_admission(%Key{} = key, window), do: ClusterDeltas.add(:rpm, key.id, window, 1)

  defp admit_tpm(%Key{tpm_limit: nil}, _window, _now), do: :ok

  defp admit_tpm(%Key{} = key, window, now) do
    if count(:tpm, key.id, window) < key.tpm_limit do
      :ok
    else
      rollback_rpm(key, window)
      {:error, {:rate_limited, key, :tpm, retry_after_second(now)}}
    end
  end

  defp rollback_rpm(%Key{rpm_limit: nil}, _window), do: :ok

  defp rollback_rpm(%Key{} = key, window),
    do: RateLimiter.add(bucket(:rpm, key.id), window, expiry(window), -1)

  defp total_tokens(usage) do
    (Pricing.uncached_input(usage) || 0) + (usage["cache_write_tokens"] || 0) +
      (usage["cache_write_5m_tokens"] || 0) + (usage["cache_write_1h_tokens"] || 0) +
      (usage["output_tokens"] || 0)
  end
end
