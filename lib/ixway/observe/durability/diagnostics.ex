defmodule Ixway.Observe.Durability.Diagnostics do
  @moduledoc false
  require Logger

  @handler "ixway-observe-durability-sql"
  @query_event [:ixway, :repo, :query]
  @timing_key {__MODULE__, :timing}
  @log_key {__MODULE__, :warnings}
  @warning_interval 60_000

  @doc "Installs a timing-only telemetry handler for durability queries."
  @spec attach() :: :ok | {:error, :already_exists}
  def attach do
    :telemetry.detach(@handler)
    :telemetry.attach(@handler, @query_event, &__MODULE__.timing/4, nil)
  end

  @doc "Removes the durability query handler from this node."
  @spec detach() :: :ok | {:error, :not_found}
  def detach, do: :telemetry.detach(@handler)

  # Ecto calls this handler in the query caller. Record timing only, leaving
  # SQL, params, errors and selected rows outside the diagnostic packet.
  @doc "Records probe timings in the calling process without copying SQL, parameters or rows."
  @spec timing(event :: [atom()], measurements :: map(), metadata :: map(), config :: term()) ::
          :ok | map() | nil
  def timing(_event, measurements, %{options: [durability_probe: true]}, _config) do
    Process.put(@timing_key, %{
      checkout_us: microseconds(measurements[:queue_time]),
      query_us: microseconds(measurements[:query_time]),
      decode_us: microseconds(measurements[:decode_time])
    })
  end

  def timing(_event, _measurements, _metadata, _config), do: :ok

  @doc "Runs one probe with isolated timings and restores the caller’s previous measurements."
  @spec measure(query :: (-> result)) :: {result | {:error, Exception.t() | :driver_exit}, map()}
        when result: var
  def measure(query) do
    before = Process.delete(@timing_key)
    started = System.monotonic_time()

    try do
      result = call(query)
      timing = Process.get(@timing_key, %{checkout_us: nil, query_us: nil, decode_us: nil})
      elapsed_us = microseconds(System.monotonic_time() - started)
      {result, Map.merge(timing, %{elapsed_us: elapsed_us, sqlstate: sqlstate(result)})}
    after
      restore_timing(before)
    end
  end

  @doc "Rate-limits repeated warnings by phase and reason and counts suppressed occurrences."
  @spec warn(phase :: atom(), reason :: atom(), fields :: map()) :: :ok
  def warn(phase, reason, fields) do
    key = {phase, reason}
    now = System.monotonic_time(:millisecond)
    warnings = Process.get(@log_key, %{})
    {last, suppressed} = Map.get(warnings, key, {nil, 0})

    if is_nil(last) or now - last >= @warning_interval do
      Process.put(@log_key, Map.put(warnings, key, {now, 0}))

      Logger.warning(fn ->
        payload = Map.merge(fields, %{phase: phase, reason: reason, suppressed: suppressed})
        "IXWAY_DURABILITY_WITNESS " <> Jason.encode!(payload)
      end)
    else
      Process.put(@log_key, Map.put(warnings, key, {last, suppressed + 1}))
    end

    :ok
  end

  defp call(query) do
    query.()
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error, RuntimeError] -> {:error, error}
  catch
    :exit, _ -> {:error, :driver_exit}
  end

  defp sqlstate({:error, %Postgrex.Error{postgres: %{pg_code: code}}})
       when is_binary(code) and byte_size(code) == 5,
       do: code

  defp sqlstate(_result), do: nil

  defp restore_timing(nil), do: Process.delete(@timing_key)
  defp restore_timing(timing), do: Process.put(@timing_key, timing)

  defp microseconds(nil), do: nil
  defp microseconds(value), do: System.convert_time_unit(value, :native, :microsecond)
end
