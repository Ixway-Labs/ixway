defmodule Ixway.Gateway.EngineCapacity do
  @moduledoc """
  Timestamped engine observations, replicated off the request path.

  Every quantity is optional: an Ollama residency observation makes no claim
  about queue depth. Readers use local ETS only. Missing, failed, stale or
  superseded observations are unknown, never evidence that an engine is idle.
  The owner is deterministic over connected nodes. Its boot generation and
  per-backend sequence fence late results; the topology fingerprint fences
  results from a replaced endpoint or deployment. These are placement signals,
  not distributed admission permits.
  """
  use GenServer

  alias Ixway.Gateway.Registry

  @table __MODULE__.Snapshots
  @topic "gateway:engine_capacity"
  @quantities ~w(queued_requests running_requests kv_usage token_capacity waiting_uncached_tokens max_running_requests warm_models)a
  @counts @quantities -- [:kv_usage, :warm_models]
  @adapters [:ollama, :vllm, :sglang, :llamacpp, :trt_llm]

  @type snapshot :: map()
  @type unknown ::
          :disabled | :missing | :stale | :revision_mismatch | :unavailable | :poll_failed

  @doc "Starts the local owner of replicated engine observations."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Names the PubSub topic carrying batches of engine observations."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Checks that telemetry was explicitly enabled and the backend has not been disabled."
  @spec enabled?(map()) :: boolean()
  def enabled?(backend) do
    Map.get(Map.get(backend, :telemetry) || %{}, "enabled") == true and
      Map.get(backend, :lifecycle, :ready) != :disabled
  end

  @doc "The connected owner of this endpoint's passive polling."
  @spec owner(String.t(), [node()]) :: node()
  def owner(id, nodes \\ [node() | Node.list()]) do
    nodes = nodes |> Enum.uniq() |> Enum.sort()
    Enum.at(nodes, :erlang.phash2(id, max(length(nodes), 1))) || node()
  end

  @doc "Opaque identity of the configured endpoint and its telemetry contract."
  @spec fingerprint(map()) :: binary()
  def fingerprint(backend) do
    backend
    |> Map.take([:id, :base_url, :auth, :engine, :telemetry, :deployment_revision])
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc "Returns a fresh engine snapshot or the reason capacity is unknown."
  @spec lookup(map() | String.t()) :: {:ok, snapshot()} | {:unknown, unknown()}
  def lookup(backend) do
    case status(backend) do
      %{state: :fresh, snapshot: snapshot} -> {:ok, snapshot}
      %{state: reason} -> {:unknown, reason}
    end
  end

  @doc "Includes the last observation for a dashboard even when it is unusable."
  @spec status(map() | String.t()) :: %{
          state: atom(),
          snapshot: map() | nil,
          age_ms: integer() | nil
        }
  def status(id) when is_binary(id) do
    case Registry.dispatch_backend(id) do
      {:ok, backend} -> status(backend)
      :error -> empty(:missing)
    end
  end

  def status(%{id: id} = backend) do
    if enabled?(backend), do: read(id, fingerprint(backend)), else: empty(:disabled)
  end

  defp read(id, fingerprint) do
    case :ets.lookup(@table, id) do
      [{^id, stored, snapshot, received, expires}] ->
        age = max(System.monotonic_time(:millisecond) - received, 0) + snapshot.age_at_receive_ms

        state =
          cond do
            stored != fingerprint -> :revision_mismatch
            snapshot.source != owner(id) -> :revision_mismatch
            System.monotonic_time(:millisecond) >= expires -> :stale
            snapshot.available == false -> :poll_failed
            true -> :fresh
          end

        %{state: state, snapshot: snapshot, age_ms: age}

      [] ->
        empty(:missing)
    end
  rescue
    ArgumentError -> empty(:unavailable)
  end

  defp empty(reason), do: %{state: reason, snapshot: nil, age_ms: nil}

  @doc "Builds a transport envelope; it contains no endpoint URL or credential."
  @spec envelope(map(), {:ok, map()} | {:error, atom()}, term(), non_neg_integer()) :: map()
  def envelope(backend, result, generation, sequence) do
    snapshot =
      case result do
        {:ok, fields} ->
          Map.merge(
            Map.new(@quantities, &{&1, nil}),
            Map.take(fields, @quantities ++ [:adapter, :metadata, :engine_version, :observed_at])
          )

        {:error, reason} ->
          Map.merge(Map.new(@quantities, &{&1, nil}), %{
            error: reason,
            adapter: declared_adapter(backend)
          })
      end

    %{
      id: backend.id,
      fingerprint: fingerprint(backend),
      snapshot:
        Map.merge(snapshot, %{
          available: match?({:ok, _}, result),
          observed_at: snapshot[:observed_at] || DateTime.utc_now(),
          stale_ms: telemetry(backend, "stale_ms", 5_000),
          source: node(),
          provenance: :engine,
          schema_version: 1,
          deployment_revision: Map.get(backend, :deployment_revision),
          generation: generation,
          sequence: sequence
        })
    }
  end

  defp declared_adapter(backend) do
    selected = telemetry(backend, "adapter", to_string(Map.get(backend, :engine)))
    Enum.find(@adapters, &(Atom.to_string(&1) == selected))
  end

  @doc "Submits a batch of observations for ownership, sequence and topology checks."
  @spec ingest_batch([map()]) :: :ok
  def ingest_batch(batch), do: GenServer.call(__MODULE__, {:ingest, batch})

  @doc "Publishes a bounded coalesced owner batch to the connected gateways."
  @spec broadcast([map()]) :: :ok
  def broadcast(batch),
    do: Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:engine_capacity, batch})

  @doc "Reads a telemetry setting with a caller-supplied default for an absent key."
  @spec telemetry(map(), String.t(), term()) :: term()
  def telemetry(backend, key, default),
    do: Map.get(Map.get(backend, :telemetry) || %{}, key, default)

  @doc false
  @spec reset() :: :ok
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)
    Process.send_after(self(), :prune, 5_000)
    {:ok, %{}}
  end

  @impl true
  def handle_call({:ingest, batch}, _from, state) do
    ingest(batch)
    {:reply, :ok, state}
  end

  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:engine_capacity, batch}, state) do
    ingest(batch)
    {:noreply, state}
  end

  def handle_info(:prune, state) do
    Enum.each(:ets.tab2list(@table), &prune_entry/1)

    Process.send_after(self(), :prune, 5_000)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp prune_entry({id, fingerprint, _snapshot, _received, _expires}) do
    case Registry.dispatch_backend(id) do
      {:ok, backend} ->
        if not enabled?(backend) or fingerprint(backend) != fingerprint,
          do: :ets.delete(@table, id)

      :error ->
        :ets.delete(@table, id)
    end
  end

  defp ingest(batch) when is_list(batch), do: Enum.each(Enum.take(batch, 512), &store/1)
  defp ingest(_invalid), do: :ok

  defp store(%{id: id, fingerprint: fingerprint, snapshot: snapshot}) when is_map(snapshot) do
    with {:ok, backend} <- Registry.dispatch_backend(id),
         true <- enabled?(backend),
         true <- fingerprint(backend) == fingerprint,
         true <- valid?(snapshot),
         true <- snapshot.source == owner(id),
         true <- newer?(id, fingerprint, snapshot) do
      now = System.monotonic_time(:millisecond)
      age = max(DateTime.diff(DateTime.utc_now(), snapshot.observed_at, :millisecond), 0)
      stale_ms = min(snapshot.stale_ms, telemetry(backend, "stale_ms", 5_000))

      snapshot =
        Map.merge(Map.new(@quantities, &{&1, nil}), snapshot)
        |> Map.put(:age_at_receive_ms, age)
        |> Map.put(:stale_ms, stale_ms)

      :ets.insert(@table, {id, fingerprint, snapshot, now, now + max(stale_ms - age, 0)})
    else
      _ -> :ok
    end
  end

  defp store(_invalid), do: :ok

  defp valid?(snapshot) do
    valid_snapshot_identity?(snapshot) and valid_snapshot_freshness?(snapshot) and
      valid_quantities?(snapshot)
  rescue
    _ -> false
  end

  defp valid_snapshot_identity?(snapshot) do
    is_atom(snapshot[:source]) and valid_generation?(snapshot[:generation]) and
      is_integer(snapshot[:sequence]) and snapshot.sequence >= 0 and
      is_boolean(snapshot[:available]) and snapshot[:schema_version] == 1
  end

  defp valid_snapshot_freshness?(snapshot) do
    match?(%DateTime{}, snapshot[:observed_at]) and is_integer(snapshot[:stale_ms]) and
      snapshot.stale_ms in 250..300_000 and
      DateTime.diff(snapshot.observed_at, DateTime.utc_now(), :millisecond) <= 1_000
  end

  defp valid_quantities?(snapshot) do
    Enum.all?(@counts, fn field ->
      value = snapshot[field]
      is_nil(value) or (is_integer(value) and value >= 0 and value <= 1_000_000_000_000_000)
    end) and valid_fraction?(snapshot[:kv_usage]) and valid_residency?(snapshot[:warm_models]) and
      snapshot[:adapter] in [nil | @adapters]
  end

  defp valid_fraction?(nil), do: true
  defp valid_fraction?(value), do: is_number(value) and value >= 0 and value <= 1

  defp valid_residency?(nil), do: true

  defp valid_residency?(models) when is_list(models) and length(models) <= 1_024,
    do: Enum.all?(models, &(is_binary(&1) and byte_size(&1) in 1..255))

  defp valid_residency?(_models), do: false

  defp valid_generation?({boot, nonce}), do: is_integer(boot) and is_integer(nonce)
  defp valid_generation?(_invalid), do: false

  defp newer?(id, fingerprint, snapshot) do
    case :ets.lookup(@table, id) do
      [{^id, ^fingerprint, old, _, expires}] when old.source == snapshot.source ->
        # A clock correction can give a restarted poller a lower boot stamp.
        # Once the old lease on freshness has expired it cannot fence a newly
        # observed result forever. Delayed packets retain their original age.
        expires <= System.monotonic_time(:millisecond) or
          {snapshot.generation, snapshot.sequence} > {old.generation, old.sequence}

      _ ->
        true
    end
  end
end
