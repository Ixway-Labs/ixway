defmodule Ixway.Latency.Rolling do
  @moduledoc """
  Rebuilds a fifteen-minute rolling performance window from durable settlement
  every thirty seconds on each node. Shared ledger rows provide restart and
  cluster recovery without double-counting PubSub deliveries. No prompt or
  credential is read, and no synthetic provider requests are made.

  First-byte and completion durations start at upstream dispatch, excluding
  gateway admission wait. First-byte is not necessarily first semantic token;
  completion includes relay/client backpressure. Errors remain in coverage but
  never improve latency averages. Only successful streaming responses contribute
  throughput. The rolling window describes the observed workload, not a
  controlled benchmark or a completion guarantee. At most 4,096 recent
  backend/model/mode groups are projected; absent groups remain unknown.
  """
  use GenServer
  require Logger
  alias Ixway.Gateway.{Registry, RollingLatency}
  alias Ixway.Repo

  @doc "Starts the process that refreshes the rolling latency window."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    RollingLatency.init_table()
    if Application.get_env(:ixway, :warm_caches, true), do: send(self(), :refresh)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:refresh, state) do
    try do
      refresh()
    rescue
      _exception in [DBConnection.ConnectionError, Postgrex.Error] ->
        Logger.warning(
          "Provider latency refresh unavailable; stale measurements will not rank traffic"
        )
    end

    Process.send_after(self(), :refresh, 30_000)
    {:noreply, state}
  end

  @doc "Rebuilds the recent performance window from settled requests at the supplied time."
  @spec refresh(DateTime.t()) :: map()
  def refresh(at \\ DateTime.utc_now()) do
    backends = Enum.map(Registry.backends(), & &1.id)
    since = DateTime.add(at, -900, :second)

    result =
      Repo.query!(
        """
        WITH observations AS (
          SELECT backend_id, resolved_model, stream, completed_at,
            (status = 'ok' AND http_status BETWEEN 200 AND 299 AND NOT interrupted
             AND upstream_started_at >= requested_at
             AND first_byte_at >= upstream_started_at AND completed_at >= first_byte_at) AS eligible,
            EXTRACT(EPOCH FROM (first_byte_at - upstream_started_at)) * 1000 AS ttft,
            EXTRACT(EPOCH FROM (completed_at - upstream_started_at)) * 1000 AS duration,
            EXTRACT(EPOCH FROM (completed_at - first_byte_at)) AS generation_seconds,
            CASE WHEN jsonb_typeof(usage->'output_tokens') = 'number'
              THEN (usage->>'output_tokens')::double precision END AS output_tokens
          FROM gateway_requests
          WHERE completed_at >= $1 AND completed_at <= $2 AND requested_at <= $2
            AND backend_id = ANY($3) AND resolved_model IS NOT NULL
            AND upstream_started_at IS NOT NULL
            AND request_subclass IS DISTINCT FROM 'probe'
            AND COALESCE(routing_decision #>> '{semantic_cache,verdict}', '') NOT IN ('exact_hit', 'similarity_hit')
        )
        SELECT backend_id, resolved_model, stream, count(*),
          count(*) FILTER (WHERE eligible),
          avg(ttft) FILTER (WHERE eligible), avg(duration) FILTER (WHERE eligible),
          max(completed_at) FILTER (WHERE eligible),
          sum(output_tokens) FILTER (WHERE eligible AND stream AND generation_seconds > 0 AND output_tokens > 0)
            / NULLIF(sum(generation_seconds) FILTER
              (WHERE eligible AND stream AND generation_seconds > 0 AND output_tokens > 0), 0),
          count(*) FILTER (WHERE eligible AND stream AND generation_seconds > 0 AND output_tokens > 0)
        FROM observations GROUP BY backend_id, resolved_model, stream
        ORDER BY max(completed_at) DESC, backend_id, resolved_model, stream
        LIMIT 4096
        """,
        [since, at, backends],
        timeout: 15_000
      )

    snapshot =
      Map.new(result.rows, fn [
                                backend,
                                model,
                                stream,
                                total,
                                samples,
                                ttft,
                                duration,
                                last,
                                tps,
                                throughput_samples
                              ] ->
        {{backend, model, stream},
         %{
           total: total,
           samples: samples,
           excluded: total - samples,
           ttft_ms: number(ttft),
           duration_ms: number(duration),
           output_tps: number(tps),
           throughput_samples: throughput_samples,
           last_sample_at: unix(last),
           observed_at: DateTime.to_unix(at),
           window_seconds: 900
         }}
      end)

    RollingLatency.publish(snapshot)
    snapshot
  end

  defp number(nil), do: nil
  defp number(%Decimal{} = value), do: Decimal.to_float(value)
  defp number(value), do: value
  defp unix(nil), do: nil

  defp unix(%NaiveDateTime{} = value),
    do: value |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()

  defp unix(%DateTime{} = value), do: DateTime.to_unix(value)
end
