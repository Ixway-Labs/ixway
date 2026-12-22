defmodule Ixway.SharedRuntime.TenantMetrics do
  @moduledoc """
  Bounded, boot-local tenant diagnostics for a trusted composed runtime.

  The composition starts the cache with its exact cell and boot, then samples
  its assigned tenants off-path with fresh, delegated read contexts. HTTP
  readers use an independently verified runtime read context and see only a
  fresh sample with the exact same assignment and authority fences.
  """
  use GenServer

  alias Ixway.SharedRuntime.{Context, SQL}

  @fresh_ms 45_000
  @row_limit 10_000
  @probe_timeout_ms 250
  @probe_sql """
  WITH scope AS MATERIALIZED (SELECT ixway_scope.current_tenant() AS tenant_id)
  SELECT
    (SELECT count(*) FROM (
       SELECT 1 FROM public.routing_control_state
       WHERE tenant_id = scope.tenant_id LIMIT $2
     ) AS control_rows),
    (SELECT count(*) FROM (
       SELECT 1 FROM public.routing_tariff_imports
       WHERE tenant_id = scope.tenant_id LIMIT $2
     ) AS tariff_imports)
  FROM scope
  WHERE scope.tenant_id = $1::text::uuid
    AND pg_catalog.row_security_active('public.routing_control_state')
    AND pg_catalog.row_security_active('public.routing_tariff_imports')
  """

  @type refusal :: :unauthenticated | :runtime_metrics_unavailable

  @doc "Starts a bounded diagnostics process for the given cell and boot identity."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Sample routing gauges with a current assignment-scoped read credential."
  @spec sample(
          adapter :: module(),
          context :: Context.t(),
          repo :: module(),
          server :: GenServer.server()
        ) :: :ok | {:error, refusal()}
  def sample(adapter, context, repo, server \\ __MODULE__)

  def sample(adapter, %Context{purpose: :runtime_metrics_sample} = context, repo, server) do
    assignment = Context.scope_key(context)

    with :ok <- Context.validate(adapter, context),
         {:ok, started} <- cache(server, {:start_sample, assignment}),
         result = probe(adapter, context, repo),
         :ok <- Context.validate(adapter, context),
         :ok <- cache(server, {:store_sample, assignment, started, result}) do
      sample_result(result)
    end
    |> normalize_refusal()
  end

  def sample(_, _, _, _), do: {:error, :unauthenticated}

  @doc "Return the sample for the current, verified tenant diagnostics read."
  @spec latest(server :: GenServer.server()) :: {:ok, map()} | {:error, refusal()}
  def latest(server \\ __MODULE__) do
    with {:ok, %Context{purpose: :runtime_read} = context} <- Context.current(),
         {:ok, frame} <- cache(server, {:read_sample, Context.scope_key(context)}),
         {:ok, ^context} <- Context.current() do
      {:ok, response(context, frame)}
    end
    |> normalize_refusal()
  end

  @impl GenServer
  def init(opts) do
    cell = Keyword.fetch!(opts, :cell_id)
    boot = Keyword.fetch!(opts, :boot_id)
    max = Keyword.fetch!(opts, :max_assignments)

    if uuid?(cell) and uuid?(boot) and max in 1..1024 do
      {:ok,
       %{
         cell: cell,
         boot: boot,
         max: max,
         wall: Keyword.get(opts, :wall, fn -> System.system_time(:millisecond) end),
         monotonic: Keyword.get(opts, :monotonic, fn -> System.monotonic_time(:millisecond) end),
         samples: %{}
       }}
    else
      {:stop, :invalid_runtime_metrics_config}
    end
  end

  @impl GenServer
  def handle_call({:start_sample, key}, _from, state) do
    reply =
      if local?(key, state) do
        {:ok,
         %{
           tick: state.monotonic.(),
           observed_at_ms: state.wall.(),
           sequence: System.unique_integer([:positive, :monotonic])
         }}
      else
        {:error, :unauthenticated}
      end

    {:reply, reply, state}
  end

  def handle_call({:store_sample, key, started, gauge}, _from, state) do
    frame = Map.put(started, :gauge, gauge)
    samples = Map.filter(state.samples, fn {_key, entry} -> fresh?(entry, state) end)

    case store(key, frame, %{state | samples: samples}) do
      {:ok, next} -> {:reply, :ok, next}
      {:error, reason} -> {:reply, {:error, reason}, %{state | samples: samples}}
    end
  end

  def handle_call({:read_sample, key}, _from, state) do
    reply =
      if local?(key, state),
        do: fresh_sample(Map.get(state.samples, key), state),
        else: {:error, :unauthenticated}

    {:reply, reply, state}
  end

  defp store(key, frame, state) do
    cond do
      not local?(key, state) ->
        {:error, :unauthenticated}

      not fresh?(frame, state) ->
        {:error, :runtime_metrics_unavailable}

      stale_sequence?(state.samples[key], frame) ->
        {:error, :runtime_metrics_unavailable}

      map_size(state.samples) >= state.max and not Map.has_key?(state.samples, key) ->
        {:error, :runtime_metrics_unavailable}

      true ->
        {:ok, %{state | samples: Map.put(state.samples, key, frame)}}
    end
  end

  defp stale_sequence?(%{sequence: prior}, %{sequence: current}), do: prior >= current
  defp stale_sequence?(_, _), do: false

  defp fresh_sample(%{gauge: gauge} = entry, state) when is_map(gauge) do
    if fresh?(entry, state), do: {:ok, entry}, else: {:error, :runtime_metrics_unavailable}
  end

  defp fresh_sample(_, _), do: {:error, :runtime_metrics_unavailable}

  defp fresh?(%{tick: tick, observed_at_ms: at}, state) do
    (state.monotonic.() - tick) in 0..@fresh_ms and (state.wall.() - at) in 0..@fresh_ms
  end

  defp local?({cell, boot, _, _, _, _, _}, state), do: state.cell == cell and state.boot == boot

  defp probe(adapter, context, repo) do
    case SQL.transact(adapter, context, repo, :read, fn -> routing_gauges(context, repo) end) do
      {:ok, gauges} -> gauges
      {:error, _} -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp routing_gauges(context, repo) do
    case repo.query(@probe_sql, [context.tenant_id, @row_limit + 1],
           timeout: @probe_timeout_ms,
           log: false
         ) do
      {:ok, %{rows: [[control_rows, tariff_imports]]}} ->
        {:ok,
         %{
           "control_rows" => bounded_count(control_rows),
           "tariff_imports" => bounded_count(tariff_imports)
         }}

      _ ->
        {:error, :runtime_metrics_unavailable}
    end
  end

  defp bounded_count(value) when value in 0..@row_limit, do: value
  defp bounded_count(_), do: nil

  defp response(context, sample) do
    %{
      "schema_version" => 1,
      "cell_id" => context.cell_id,
      "node_instance" => context.boot_id,
      "tenant" => %{
        "id" => context.tenant_id,
        "storage_era" => context.storage_era,
        "authority_epoch" => context.authority_epoch,
        "placement_generation" => context.placement_generation
      },
      "observed_at_ms" => sample.observed_at_ms,
      "routing" => sample.gauge
    }
  end

  defp sample_result(gauges) when is_map(gauges), do: :ok
  defp sample_result(_), do: {:error, :runtime_metrics_unavailable}

  defp normalize_refusal(:ok), do: :ok
  defp normalize_refusal({:ok, _} = result), do: result
  defp normalize_refusal({:error, :runtime_metrics_unavailable} = error), do: error
  defp normalize_refusal(_), do: {:error, :unauthenticated}

  defp cache(server, request) do
    GenServer.call(server, request, 1000)
  catch
    :exit, _ -> {:error, :runtime_metrics_unavailable}
  end

  defp uuid?(value) when is_binary(value) and byte_size(value) == 36,
    do: Ecto.UUID.cast(value) == {:ok, value}

  defp uuid?(_), do: false
end
