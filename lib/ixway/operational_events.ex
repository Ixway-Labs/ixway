defmodule Ixway.OperationalEvents do
  @moduledoc """
  Optional boot-scoped operational events for an OTLP/HTTP JSON collector.

  Only a finite vocabulary of event and category pairs reaches the coalescing
  table. Producers perform an ETS increment, without formatting an envelope or
  making an export call. Every export folds one interval into a bounded batch.
  Counters reset with the exporter and cover only its subscribed event sources.
  """

  use GenServer

  require Logger

  alias Ixway.OperationalEvents.Source
  alias Ixway.RuntimeLifecycle

  @interval_ms 5_000
  @max_response_bytes 4_096
  @export_deadline_ms 5_000
  @zero %{observations: 0, sent_records: 0, lost_records: 0, failed_exports: 0}

  @doc "Starts the operational event exporter only when a collector endpoint is configured."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    config = Keyword.merge(Application.get_env(:ixway, __MODULE__, []), opts)

    case config[:endpoint] do
      nil -> :ignore
      "" -> :ignore
      endpoint -> start_exporter(endpoint, config)
    end
  end

  @doc "Reports the local exporter's state or whether it is disabled or unavailable."
  @spec status() :: map() | :disabled | :unavailable
  def status do
    case Process.whereis(__MODULE__) do
      nil -> :disabled
      _pid -> GenServer.call(__MODULE__, :status)
    end
  catch
    :exit, _reason -> :unavailable
  end

  @doc false
  @spec record([atom()], map(), map(), :ets.tid()) :: :ok
  def record(event, measurements, metadata, table) do
    case Source.classify(event, measurements, metadata) do
      {code, severity, category, count} -> increment(table, {code, severity, category}, count)
      nil -> :ok
    end
  rescue
    # Detachment removes future handler calls. An emission already in progress
    # can still reach the ETS table of a stopped exporter.
    _error in ArgumentError -> :ok
  end

  defp start_exporter(endpoint, config) do
    case URI.new(endpoint) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        GenServer.start_link(__MODULE__, {endpoint, config}, name: __MODULE__)

      _invalid ->
        Logger.warning("Operational events exporter disabled: invalid collector endpoint")
        :ignore
    end
  end

  @impl GenServer
  def init({endpoint, config}) do
    table = :ets.new(__MODULE__, [:set, :public, write_concurrency: true])
    :telemetry.detach(__MODULE__)
    :ok = :telemetry.attach_many(__MODULE__, Source.events(), &__MODULE__.record/4, table)
    increment(table, {"runtime.observer_started", 9, "physical_boot"}, 1)

    state = %{
      table: table,
      endpoint: endpoint,
      boot: Keyword.get_lazy(config, :boot, fn -> RuntimeLifecycle.status()["node_instance"] end),
      interval: Keyword.get(config, :interval_ms, @interval_ms),
      stats: Map.put(@zero, :started_at_ms, System.os_time(:millisecond))
    }

    schedule(state.interval)
    {:ok, state}
  end

  @impl GenServer
  def handle_call(:status, _from, state), do: {:reply, state.stats, state}

  @impl GenServer
  def handle_info(:flush, state) do
    {records, observations} = collect(state.table)
    stats = Map.update!(state.stats, :observations, &(&1 + observations))
    time = System.os_time(:nanosecond)
    data = payload(state.boot, time, records, stats)
    total = length(records) + 1
    stats = export(state.endpoint, data, total, stats)
    schedule(state.interval)
    {:noreply, %{state | stats: stats}}
  end

  @impl GenServer
  def terminate(_reason, _state), do: :telemetry.detach(__MODULE__)

  defp increment(table, key, count) do
    :ets.update_counter(
      table,
      key,
      {2, count, 9_007_199_254_740_991, 9_007_199_254_740_991},
      {key, 0}
    )

    :ok
  end

  defp collect(table) do
    Enum.reduce(:ets.tab2list(table), {[], 0}, fn {key, _}, {records, occurrences} ->
      [{^key, count}] = :ets.take(table, key)
      {[{key, count} | records], occurrences + count}
    end)
  end

  defp payload(boot, time, records, stats) do
    resource = [attribute("service.name", "ixway"), attribute("service.instance.id", boot)]
    heartbeat = log(time, {"runtime.coverage", 9, "physical_boot"}, stats)
    logs = Enum.map(records, fn {key, count} -> log(time, key, %{count: count}) end)

    %{
      resourceLogs: [
        %{
          resource: %{attributes: resource},
          scopeLogs: [
            %{
              scope: %{name: "ixway.operational_events", version: "1"},
              logRecords: [heartbeat | logs]
            }
          ]
        }
      ]
    }
  end

  defp log(time, {code, severity, category}, fields) do
    attributes = [
      attribute("ixway.scope", "physical_boot"),
      attribute("ixway.category", category)
      | Enum.map(fields, fn {key, value} -> attribute("ixway." <> Atom.to_string(key), value) end)
    ]

    %{
      observedTimeUnixNano: Integer.to_string(time),
      severityNumber: severity,
      eventName: code,
      body: %{stringValue: code},
      attributes: attributes
    }
  end

  defp attribute(key, value) when is_integer(value),
    do: %{key: key, value: %{intValue: Integer.to_string(value)}}

  defp attribute(key, value), do: %{key: key, value: %{stringValue: value}}

  defp export(endpoint, data, total, stats) do
    task = Task.async(fn -> post(endpoint, data, total) end)

    case Task.yield(task, @export_deadline_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, rejected}} ->
        %{
          stats
          | sent_records: stats.sent_records + total - rejected,
            lost_records: stats.lost_records + rejected
        }

      _failed ->
        %{
          stats
          | failed_exports: stats.failed_exports + 1,
            lost_records: stats.lost_records + total
        }
    end
  end

  defp post(endpoint, data, total) do
    case Req.post(endpoint,
           json: data,
           retry: false,
           redirect: false,
           raw: true,
           connect_options: [timeout: 1_000],
           receive_timeout: 2_000,
           into: &take_response/2
         ) do
      {:ok, %Req.Response{status: 200, body: body}} -> rejected(body, total)
      _failed -> :error
    end
  rescue
    _error in [ArgumentError, Req.TransportError] -> :error
  end

  defp take_response({:data, chunk}, {request, response}) do
    if byte_size(chunk) + byte_size(response.body) <= @max_response_bytes do
      {:cont, {request, %{response | body: response.body <> chunk}}}
    else
      {:halt, {request, %{response | body: :oversized}}}
    end
  end

  defp rejected("", _total), do: {:ok, 0}

  defp rejected(body, total) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"partialSuccess" => partial}} when is_map(partial) ->
        rejected_count(Map.get(partial, "rejectedLogRecords", 0), total)

      {:ok, value} when value == %{} ->
        {:ok, 0}

      _invalid ->
        :error
    end
  end

  defp rejected(_body, _total), do: :error

  defp rejected_count(count, total) when is_binary(count) do
    case Integer.parse(count) do
      {count, ""} -> rejected_count(count, total)
      _invalid -> :error
    end
  end

  defp rejected_count(count, total) when is_integer(count) and count >= 0 and count <= total,
    do: {:ok, count}

  defp rejected_count(_count, _total), do: :error

  defp schedule(interval), do: Process.send_after(self(), :flush, interval)
end
