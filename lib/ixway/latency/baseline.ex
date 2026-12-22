defmodule Ixway.Latency.Baseline do
  @moduledoc """
  Publishes each backend and model's long-run speed to
  `Ixway.Gateway.SpeedEstimate`, read from the hour buckets' speed counters
  (`ledger_rollups`, see `Ixway.Latency.Sample`) every five minutes on each
  node. No raw ledger row, prompt or credential is read, and no provider
  request is made.

  Older hours count less: each bucket is weighted `0.5 ^ (age / 72h)`,
  so evidence halves in influence every three days. Because a mean is a
  ratio of weighted sums, a model whose only traffic is months old still
  reports its old speed in full; what decays is how much that evidence
  weighs against fresh samples (the `weight` each metric carries, a
  recency-weighted sample count). Buckets older than a year are not read,
  which bounds the scan, not the evidence a quiet model keeps.

  The output rate is token-weighted (total tokens over total generation
  seconds), so long responses dominate it, as they dominate the time a
  slow model costs. First-byte time and response time are per-request
  means. Only backends currently registered are published.
  """
  use GenServer
  require Logger
  alias Ixway.Gateway.{Registry, SpeedEstimate}
  alias Ixway.Repo

  @half_life_hours 72
  @horizon_days 365
  @refresh_ms 300_000

  @query """
  WITH buckets AS (
    SELECT backend_id, resolved_model, bucket_start,
      power(0.5, EXTRACT(EPOCH FROM ($1::timestamp - bucket_start)) / 3600.0 / $2) AS w,
      stream_speed_rows, stream_first_byte_ms, throughput_rows, throughput_tokens,
      throughput_seconds, unary_speed_rows, unary_duration_ms
    FROM ledger_rollups
    WHERE bucket_start > $1::timestamp - make_interval(days => $3) AND bucket_start <= $1::timestamp
      AND backend_id = ANY($4) AND resolved_model <> ''
      AND (stream_speed_rows > 0 OR unary_speed_rows > 0)
  )
  SELECT backend_id, resolved_model,
    sum(stream_speed_rows), sum(w * stream_speed_rows), sum(w * stream_first_byte_ms),
    max(bucket_start) FILTER (WHERE stream_speed_rows > 0),
    sum(throughput_rows), sum(w * throughput_rows), sum(w * throughput_tokens),
    sum(w * throughput_seconds), max(bucket_start) FILTER (WHERE throughput_rows > 0),
    sum(unary_speed_rows), sum(w * unary_speed_rows), sum(w * unary_duration_ms),
    max(bucket_start) FILTER (WHERE unary_speed_rows > 0)
  FROM buckets GROUP BY backend_id, resolved_model
  """

  @doc "Starts the publisher of long-term per-model backend speeds."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The half-life, in hours, that weights older buckets."
  @spec half_life_hours() :: pos_integer()
  def half_life_hours, do: @half_life_hours

  @impl true
  def init(_opts) do
    SpeedEstimate.init_table()
    if Application.get_env(:ixway, :warm_caches, true), do: send(self(), :refresh)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:refresh, state) do
    try do
      refresh()
    rescue
      _exception in [DBConnection.ConnectionError, Postgrex.Error] ->
        Logger.warning("Provider speed baseline unavailable; the last published baseline stays")
    end

    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, state}
  end

  @doc "Reads the buckets as of `at`, publishes the baselines and returns them."
  @spec refresh(at :: DateTime.t()) :: map()
  def refresh(at \\ DateTime.utc_now()) do
    backends = Enum.map(Registry.backends(), & &1.id)
    naive = at |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)

    result =
      Repo.query!(@query, [naive, @half_life_hours * 1.0, @horizon_days, backends],
        timeout: 15_000
      )

    baselines = Map.new(result.rows, &baseline/1)
    SpeedEstimate.publish(baselines)
    baselines
  end

  defp baseline([
         backend,
         model,
         stream_rows,
         stream_weight,
         first_byte_ms,
         stream_newest,
         throughput_rows,
         throughput_weight,
         tokens,
         seconds,
         throughput_newest,
         unary_rows,
         unary_weight,
         duration_ms,
         unary_newest
       ]) do
    {{backend, model},
     %{
       ttft_ms: metric(first_byte_ms, stream_weight, stream_rows, stream_weight, stream_newest),
       output_tps: metric(tokens, seconds, throughput_rows, throughput_weight, throughput_newest),
       duration_ms: metric(duration_ms, unary_weight, unary_rows, unary_weight, unary_newest)
     }}
  end

  defp metric(numerator, denominator, rows, weight, newest) do
    rows = int(rows)
    denominator = float(denominator)

    if rows > 0 and denominator > 0 do
      %{
        value: float(numerator) / denominator,
        samples: rows,
        weight: float(weight),
        newest_at: unix(newest)
      }
    end
  end

  defp int(nil), do: 0
  defp int(%Decimal{} = value), do: Decimal.to_integer(value)
  defp int(value) when is_integer(value), do: value

  defp float(nil), do: 0.0
  defp float(%Decimal{} = value), do: Decimal.to_float(value)
  defp float(value) when is_number(value), do: value / 1

  defp unix(nil), do: nil

  defp unix(%NaiveDateTime{} = value),
    do: value |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()

  defp unix(%DateTime{} = value), do: DateTime.to_unix(value)
end
