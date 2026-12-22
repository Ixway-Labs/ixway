defmodule Ixway.SemanticCache do
  @moduledoc """
  Evidence-gated exact-before-similarity response cache.

  Lookup is synchronous and deadline-bounded; writes are asynchronous through
  the owning GenServer. Every entry is partitioned by a mandatory semantic
  identity and explicit cache version. A failure at any boundary is a miss.

  Defaults retain at most 1,000 entries, each at most 262,144 encoded bytes,
  for five minutes. At most eight writes may wait or execute; embedding work
  has a 50 ms deadline. Application options `max_entries`, `max_entry_bytes`,
  `ttl_ms`, `max_pending_writes` and `write_timeout_ms` tune these bounds.
  Eviction follows insertion order, including writes within one clock tick.
  Gateway identities select stateless exact-only reuse without embeddings.
  The legacy similarity API requires separately accepted evidence and an
  embedding provider; its candidates must match the current artifact generation.
  Exact entries retain source request/usage provenance and unknown cash savings.
  Concurrent misses use ordinary admission; write work is bounded separately.
  """

  use GenServer

  alias Ixway.Operator.Settings

  @table __MODULE__.Entries
  @writes __MODULE__.Writes
  @required_identity ~w(version tenant backend model dialect parameters tools system input)a

  @doc "Starts the node-local response cache and its bounded write queue."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    ensure_table()
    :ets.new(@writes, [:named_table, :set, :public, write_concurrency: true])
    :ets.insert(@writes, {:pending, 0})
    {:ok, %{}}
  end

  @doc "Checks exact identity first and considers similarity only when the reuse policy permits it."
  @spec lookup(map(), String.t()) :: {:hit, term(), map()} | {:miss, map()}
  def lookup(identity, semantic_input) when is_map(identity) and is_binary(semantic_input) do
    with :ok <- enabled_for(identity),
         :ok <- validate_identity(identity) do
      exact_key = exact_key(identity)

      case :ets.lookup(@table, {:exact, exact_key}) do
        [{{:exact, ^exact_key}, entry}] ->
          exact_result(identity, entry)

        [] ->
          exact_miss(identity, semantic_input)
      end
    else
      {:error, reason} -> {:miss, %{verdict: :disabled, reason: reason}}
    end
  rescue
    _error -> {:miss, %{verdict: :fallback, reason: :lookup_failed}}
  end

  defp exact_miss(%{reuse: :exact}, _input), do: {:miss, %{verdict: :exact_miss}}
  defp exact_miss(identity, input), do: similarity_lookup(identity, input)

  defp exact_result(identity, entry) do
    if fresh?(entry) do
      {:hit, entry.response, decision(:exact_hit, identity, entry, 1.0, 0, nil)}
    else
      delete_entry(entry)
      {:miss, %{verdict: :exact_miss, reason: :expired}}
    end
  end

  @doc "Whether an accepted semantic-cache artifact and embedder are configured."
  @spec enabled?() :: boolean()
  def enabled?, do: enabled() == :ok and not is_nil(config()[:embedder])

  @doc "Explicit, default-off stateless exact reuse needs no embedding service or semantic quality artifact."
  @spec exact_enabled?() :: boolean()
  def exact_enabled?, do: config()[:enabled] == true

  defp enabled_for(%{reuse: :exact}) do
    if exact_enabled?(), do: :ok, else: {:error, :cache_disabled}
  end

  defp enabled_for(_identity) do
    if enabled?(), do: :ok, else: {:error, :quality_not_accepted}
  end

  @doc "Queues an eligible response for storage after checking its identity, size and available capacity."
  @spec put(map(), String.t(), term()) :: :ok | {:error, term()}
  def put(identity, semantic_input, response) do
    with :ok <- enabled_for(identity),
         :ok <- validate_identity(identity),
         :ok <- write_size(identity, semantic_input, response),
         :ok <- reserve_write() do
      GenServer.cast(__MODULE__, {:put_input, identity, semantic_input, response})
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ -> {:error, :write_unavailable}
  end

  @doc false
  @spec put_sync(map(), String.t(), term()) :: :ok | {:error, term()}
  def put_sync(identity, semantic_input, response) do
    with :ok <- validate_identity(identity),
         :ok <- write_size(identity, semantic_input, response),
         :ok <- reserve_write() do
      GenServer.call(__MODULE__, {:put_input, identity, semantic_input, response})
    end
  end

  # Tests and administrative callers need confirmation; normal request writes
  # use the async `put/3` API above.
  @doc "Waits for the cache to finish a write and returns its outcome."
  @spec put(identity :: map(), semantic_input :: String.t(), response :: term(), mode :: :sync) ::
          :ok | {:error, term()}
  def put(identity, semantic_input, response, :sync),
    do: put_sync(identity, semantic_input, response)

  @doc "Removes entries for a version or the entire cache and returns the count."
  @spec invalidate(:all | {:version, String.t()}) :: non_neg_integer()
  def invalidate(:all) do
    size = :ets.info(@table, :size) || 0
    :ets.delete_all_objects(@table)
    div(size, 2)
  end

  def invalidate({:version, version}) do
    entries = :ets.match_object(@table, {{:exact, :_}, :_})

    Enum.count(entries, fn {{:exact, _key}, entry} ->
      if entry.identity.version == version do
        delete_entry(entry)
        true
      else
        false
      end
    end)
  end

  @doc "Clears this node's response entries."
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc false
  @spec sync() :: :ok
  def sync, do: GenServer.call(__MODULE__, :sync)

  @impl true
  def handle_call(:sync, _from, state), do: {:reply, :ok, state}

  def handle_call({:put_input, identity, semantic_input, response}, _from, state) do
    result = write(identity, semantic_input, response)
    release_write()
    {:reply, result, state}
  end

  @impl true
  def handle_cast({:put_input, identity, semantic_input, response}, state) do
    write(identity, semantic_input, response)
    release_write()
    {:noreply, state}
  end

  defp write(%{reuse: :exact} = identity, _input, response) do
    entry =
      build_entry(
        identity,
        nil,
        %{cost_micro: 0, artifact_generation: "stateless-exact-v1"},
        response
      )

    if :erlang.external_size(entry) <= limit(:max_entry_bytes, 262_144),
      do: insert(entry),
      else: {:error, :entry_too_large}
  end

  defp write(identity, semantic_input, response) do
    task = Task.async(fn -> embed(semantic_input) end)

    case Task.yield(task, limit(:write_timeout_ms, 50)) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, vector, metadata}} ->
        store_embedding(identity, vector, metadata, response)

      _ ->
        {:error, :embedding_failed}
    end
  end

  defp store_embedding(
         identity,
         vector,
         %{cost_micro: cost, artifact_generation: generation} = metadata,
         response
       )
       when is_integer(cost) and cost >= 0 and is_binary(generation) and
              byte_size(generation) <= 255 do
    if valid_vector?(vector) and :erlang.external_size(vector) <= 32_768 do
      entry = build_entry(identity, vector, metadata, response)

      if :erlang.external_size(entry) <= limit(:max_entry_bytes, 262_144),
        do: insert(entry),
        else: {:error, :entry_too_large}
    else
      {:error, :invalid_embedding}
    end
  end

  defp store_embedding(_identity, _vector, _metadata, _response), do: {:error, :invalid_embedding}

  defp write_size(identity, input, response) do
    if :erlang.external_size({identity, input, response}) <= limit(:max_entry_bytes, 262_144),
      do: :ok,
      else: {:error, :entry_too_large}
  end

  defp reserve_write do
    if :ets.update_counter(@writes, :pending, {2, 1}) <= limit(:max_pending_writes, 8) do
      :ok
    else
      release_write()
      {:error, :write_busy}
    end
  end

  defp release_write, do: :ets.update_counter(@writes, :pending, {2, -1})

  @doc "The configured cache identity version."
  @spec version() :: String.t()
  def version do
    case config()[:version] do
      value when is_binary(value) and byte_size(value) in 1..128 -> value
      _ -> "stateless-exact-v1"
    end
  end

  defp similarity_lookup(identity, semantic_input) do
    config = config()
    timeout = Keyword.get(config, :lookup_timeout_ms, 10)

    task = Task.async(fn -> safe_similarity(identity, semantic_input, config) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:miss, %{verdict: :fallback, reason: :lookup_timeout}}
    end
  end

  defp safe_similarity(identity, input, config) do
    similarity(identity, input, config)
  rescue
    _ -> {:miss, %{verdict: :fallback, reason: :embedding_failed}}
  catch
    _kind, _reason -> {:miss, %{verdict: :fallback, reason: :embedding_failed}}
  end

  defp similarity(identity, semantic_input, config) do
    with {:ok, query, metadata} <- embed(semantic_input),
         true <- valid_vector?(query) do
      domain = domain_key(identity)
      limit = Keyword.get(config, :max_candidates, 32)
      threshold = Keyword.get(config, :threshold, 0.95)

      winner =
        @table
        |> candidates(domain, limit)
        |> Enum.filter(fn {_key, entry} ->
          fresh?(entry) and entry.artifact_generation == metadata.artifact_generation
        end)
        |> Enum.map(fn {_key, entry} -> {cosine(query, entry.vector), entry} end)
        |> Enum.max_by(&elem(&1, 0), fn -> nil end)

      case winner do
        {score, entry} when score >= threshold ->
          {:hit, entry.response,
           decision(
             :similarity_hit,
             identity,
             entry,
             score,
             metadata.cost_micro,
             metadata.artifact_generation
           )}

        nil ->
          {:miss, miss_decision(identity, threshold, metadata, nil)}

        {score, _entry} ->
          {:miss, miss_decision(identity, threshold, metadata, score)}
      end
    else
      _ -> {:miss, %{verdict: :fallback, reason: :embedding_failed}}
    end
  end

  defp candidates(table, domain, limit) do
    case :ets.select(table, [{{{:similarity, domain, :_}, :_}, [], [:"$_"]}], limit) do
      :"$end_of_table" -> []
      {rows, _continuation} -> rows
    end
  end

  defp miss_decision(identity, threshold, metadata, score) do
    %{
      verdict: :similarity_miss,
      lookup_hash: exact_key(identity),
      artifact_generation: metadata.artifact_generation,
      threshold: threshold,
      score: score,
      fallback: :upstream,
      ixway_cost_micro: metadata.cost_micro,
      avoided_cost_micro: nil,
      net_saving_micro: -metadata.cost_micro
    }
  end

  defp decision(verdict, identity, entry, score, cost, generation) do
    avoided = Map.get(entry.response, :source_cost_micro)

    %{
      verdict: verdict,
      lookup_hash: exact_key(identity),
      entry_hash: entry.exact_key,
      artifact_generation: generation || entry.artifact_generation,
      threshold: if(verdict == :exact_hit, do: 1.0, else: config()[:threshold]),
      score: score,
      fallback: :upstream,
      ixway_cost_micro: cost,
      avoided_cost_micro: avoided,
      net_saving_micro: if(is_integer(avoided), do: avoided - cost, else: nil),
      source_request_id: Map.get(entry.response, :source_request_id),
      source_usage: Map.get(entry.response, :usage)
    }
  end

  defp build_entry(identity, vector, metadata, response) do
    %{
      exact_key: exact_key(identity),
      domain_key: domain_key(identity),
      identity: identity,
      vector: vector,
      artifact_generation: metadata.artifact_generation,
      ixway_cost_micro: metadata.cost_micro,
      response: response,
      inserted_at: System.monotonic_time(:millisecond),
      insert_order: System.unique_integer([:positive, :monotonic]),
      expires_at: System.monotonic_time(:millisecond) + limit(:ttl_ms, 300_000)
    }
  end

  defp insert(entry) do
    metadata =
      :ets.select(@table, [
        {{{:exact, :"$1"}, %{expires_at: :"$2", insert_order: :"$3", domain_key: :"$4"}}, [],
         [{{:"$1", :"$2", :"$3", :"$4"}}]}
      ])

    now = System.monotonic_time(:millisecond)

    Enum.each(metadata, fn {key, expires, _order, domain} ->
      if expires <= now, do: delete_keys(key, domain)
    end)

    live = Enum.filter(metadata, fn {_key, expires, _, _} -> expires > now end)

    if :ets.lookup(@table, {:exact, entry.exact_key}) == [] and
         length(live) >= limit(:max_entries, 1_000) do
      {key, _, _, domain} = Enum.min_by(live, &elem(&1, 2))
      delete_keys(key, domain)
    end

    :ets.insert(@table, {{:exact, entry.exact_key}, entry})
    :ets.insert(@table, {{:similarity, entry.domain_key, entry.exact_key}, entry})
    :ok
  end

  defp delete_keys(key, domain) do
    :ets.delete(@table, {:exact, key})
    :ets.delete(@table, {:similarity, domain, key})
  end

  defp delete_entry(entry) do
    :ets.delete_object(@table, {{:exact, entry.exact_key}, entry})
    :ets.delete_object(@table, {{:similarity, entry.domain_key, entry.exact_key}, entry})
  end

  defp fresh?(%{expires_at: expiry}), do: expiry > System.monotonic_time(:millisecond)
  defp fresh?(_entry), do: false

  defp limit(name, default) do
    case Keyword.get(config(), name, default) do
      value when is_integer(value) and value > 0 -> value
      _ -> default
    end
  end

  defp exact_key(identity), do: hash(identity)
  defp domain_key(identity), do: identity |> Map.delete(:input) |> hash()

  defp hash(value),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(value)) |> Base.encode16(case: :lower)

  defp validate_identity(identity) do
    case Enum.find(@required_identity, &(not Map.has_key?(identity, &1))) do
      nil -> :ok
      field -> {:error, {:missing_identity, field}}
    end
  end

  defp embed(text) do
    case config()[:embedder] do
      module when is_atom(module) and not is_nil(module) -> module.embed(text)
      _ -> {:error, :embedder_unavailable}
    end
  rescue
    _ -> {:error, :embedding_failed}
  catch
    _kind, _reason -> {:error, :embedding_failed}
  end

  defp enabled do
    config = config()

    # Neither evidence key is configured on an ordinary deployment, so an
    # absent override reads as false rather than raising.
    if config[:enabled] and
         (config[:evidence_override] == true or accepted_evidence?(config[:evidence])),
       do: :ok,
       else: {:error, :quality_not_accepted}
  end

  defp accepted_evidence?(%{
         accepted: true,
         split: :session,
         task_score: task,
         baseline_score: baseline,
         false_hit_rate: false_hits,
         baseline_false_hit_rate: baseline_false_hits
       })
       when task > baseline and false_hits <= baseline_false_hits,
       do: true

  defp accepted_evidence?(_evidence), do: false

  defp valid_vector?(vector) when is_list(vector),
    do: vector != [] and Enum.all?(vector, &(is_float(&1) and &1 == &1))

  defp valid_vector?(_vector), do: false

  defp cosine(left, right) when length(left) == length(right) do
    dot = Enum.zip_reduce(left, right, 0.0, fn x, y, acc -> acc + x * y end)
    left_norm = :math.sqrt(Enum.reduce(left, 0.0, fn x, acc -> acc + x * x end))
    right_norm = :math.sqrt(Enum.reduce(right, 0.0, fn x, acc -> acc + x * x end))
    if left_norm == 0.0 or right_norm == 0.0, do: -1.0, else: dot / (left_norm * right_norm)
  end

  defp cosine(_left, _right), do: -1.0

  defp ensure_table do
    :ets.new(@table, [:named_table, :ordered_set, :public, read_concurrency: true])
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp config do
    Application.get_env(:ixway, __MODULE__, [])
    |> Keyword.put(:enabled, Settings.value!("semantic_cache.enabled"))
    |> Keyword.put(:threshold, Settings.value!("semantic_cache.threshold"))
    |> Keyword.put(
      :lookup_timeout_ms,
      Settings.value!("semantic_cache.lookup_timeout_ms")
    )
    |> Keyword.put(
      :max_candidates,
      Settings.value!("semantic_cache.max_candidates")
    )
  end
end
