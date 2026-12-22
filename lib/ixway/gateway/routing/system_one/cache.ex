defmodule Ixway.Gateway.Routing.SystemOne.Cache do
  @moduledoc """
  Scoped ETS projection. Newer task evidence wins; answer escalation is
  monotonic.

  Task intent's `kind` evidence (ADR-0287) lives here too: per exact ask
  under `"kind"`, where newer evidence wins as task evidence does, and per
  session under `"carry"` (`Ixway.Gateway.Routing.TaskIntent.carry_key/4`),
  merged by `merge_carry/2`. Any other purpose merges newest-first, so a
  purpose this node does not know yet can never crash the owner.

  The cache has no general eviction: at `max_entries` it stops accepting new
  keys (`full?/0`) and says so once in the log. Task intent evidence is the
  one kind with a lifetime of its own — a `kind` judgment or carried label
  older than `TaskIntent.carry_ttl_ms/0` can never be used — so a sweep
  drops it, and frees its keys, every minute.
  """
  use GenServer
  require Logger
  alias Ixway.Gateway.Routing.TaskIntent
  @table :ixway_system_one_evidence
  @sweep_ms 60_000

  @doc "Starts the bounded local projection of task and escalation evidence."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{limit: Keyword.get(opts, :max_entries, 100_000), count: 0, archived: MapSet.new()}}
  end

  @doc "Merges a judgment into its scoped entry with the supplied call timeout."
  @spec put(key :: term(), evidence :: map(), timeout :: timeout()) :: :ok | :full | :archived
  def put(key, evidence, timeout \\ 5_000),
    do: GenServer.call(__MODULE__, {:put, key, evidence}, timeout)

  @doc "Whether the cache has refused a new key since it last had room."
  @spec full?() :: boolean()
  def full? do
    :ets.member(@table, :full)
  rescue
    ArgumentError -> false
  end

  @doc false
  @spec sweep() :: :ok
  def sweep, do: GenServer.call(__MODULE__, :sweep)

  @doc "Marks the projection warm only if the process that began warming it still owns the table."
  @spec ready(owner :: pid() | nil) :: :ok | :stale
  def ready(owner) do
    if is_pid(owner) and Process.whereis(__MODULE__) == owner,
      do: GenServer.call(owner, :ready),
      else: :stale
  catch
    :exit, _reason -> :stale
  end

  @doc "Checks whether initial evidence loading has completed on this node."
  @spec warmed?() :: boolean()
  def warmed? do
    :ets.member(@table, :ready)
  rescue
    ArgumentError -> false
  end

  @doc "Reads scoped evidence from the current projection."
  @spec lookup(key :: term()) :: {:ok, map()} | :none | :unavailable
  def lookup(key) do
    table = :ets.whereis(@table)

    if :ets.member(table, :ready) do
      lookup_ready(table, key)
    else
      :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  defp lookup_ready(table, key) do
    case :ets.lookup(table, key) do
      [{^key, evidence}] -> {:ok, evidence}
      [] -> if(:ets.member(table, :full), do: :unavailable, else: :none)
    end
  end

  @doc "Withdraws cached evidence for one campaign."
  @spec remove_campaign(String.t()) :: :ok
  def remove_campaign(id), do: GenServer.call(__MODULE__, {:remove_campaign, id})

  @doc "Clears the local evidence projection and its readiness marker."
  @spec reset() :: :ok
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def handle_call({:put, key, incoming}, _from, state) do
    if Enum.any?(incoming, fn {_, row} ->
         is_map(row) and MapSet.member?(state.archived, row["campaign_id"])
       end) do
      {:reply, :archived, state}
    else
      put_evidence(key, incoming, state)
    end
  end

  def handle_call({:remove_campaign, id}, _from, state) do
    keys =
      :ets.foldl(
        fn
          {key, evidence}, acc when is_map(evidence) ->
            if campaign_evidence?(evidence, id),
              do: [key | acc],
              else: acc

          _, acc ->
            acc
        end,
        [],
        @table
      )

    Enum.each(keys, &:ets.delete(@table, &1))
    if keys != [], do: :ets.delete(@table, :full)

    {:reply, :ok,
     %{state | count: state.count - length(keys), archived: MapSet.put(state.archived, id)}}
  end

  def handle_call(:ready, _from, state) do
    :ets.insert(@table, {:ready, true})
    {:reply, :ok, state}
  end

  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, %{state | count: 0, archived: MapSet.new()}}
  end

  def handle_call(:sweep, _from, state), do: {:reply, :ok, expire(state)}

  @impl true
  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, expire(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Drops Task intent evidence past its lifetime: a whole entry when nothing
  # else is left in it, which gives its key back to a full cache.
  defp expire(state) do
    cutoff = System.system_time(:millisecond) - TaskIntent.carry_ttl_ms()

    changes =
      :ets.foldl(
        fn
          {key, evidence}, acc when is_map(evidence) ->
            case Map.reject(evidence, &expired?(&1, cutoff)) do
              ^evidence -> acc
              left -> [{key, left} | acc]
            end

          _flag, acc ->
            acc
        end,
        [],
        @table
      )

    Enum.each(changes, fn
      {key, left} when map_size(left) == 0 -> :ets.delete(@table, key)
      {key, left} -> :ets.insert(@table, {key, left})
    end)

    count = state.count - Enum.count(changes, fn {_key, left} -> map_size(left) == 0 end)
    if count < state.limit, do: :ets.delete(@table, :full)
    %{state | count: count}
  end

  defp expired?({"kind", %{"evaluated_at_ms" => at}}, cutoff) when is_integer(at), do: at < cutoff

  defp expired?({"carry", carry}, cutoff) when is_map(carry) do
    newest =
      [
        get_in(carry, ["latest", "evaluated_at_ms"]),
        get_in(carry, ["accepted", "evaluated_at_ms"])
      ]
      |> Enum.filter(&is_integer/1)
      |> Enum.max(fn -> nil end)

    is_integer(newest) and newest < cutoff
  end

  defp expired?(_purpose, _cutoff), do: false

  defp put_evidence(key, incoming, state) do
    case :ets.lookup(@table, key) do
      [{^key, old}] ->
        :ets.insert(@table, {key, merge(old, incoming)})
        {:reply, :ok, state}

      [] when state.count < state.limit ->
        :ets.insert(@table, {key, incoming})
        {:reply, :ok, %{state | count: state.count + 1}}

      [] ->
        unless :ets.member(@table, :full) do
          Logger.warning(
            "System One evidence cache is full (#{state.limit} entries): new judgments " <>
              "are not cached on this node until entries expire or it restarts"
          )
        end

        :ets.insert(@table, {:full, true})
        {:reply, :full, state}
    end
  end

  defp campaign_evidence?(evidence, id),
    do: Enum.any?(evidence, fn {_, value} -> is_map(value) and value["campaign_id"] == id end)

  @doc false
  @spec merge(old :: map(), incoming :: map()) :: map()
  def merge(old, incoming) do
    Map.merge(old, incoming, fn
      "answer", prior, _new -> prior
      "carry", prior, new -> merge_carry(prior, new)
      _purpose, prior, new -> newer(prior, new)
    end)
  end

  defp newer(%{"order" => prior_order} = prior, %{"order" => order} = new),
    do: if(order > prior_order, do: new, else: prior)

  defp newer(prior, _new), do: prior

  @doc """
  A session's carried task label (ADR-0287). Two independent parts:

    * `accepted` — the label of the newest *decisive* judgment: a confident
      task replaces it, a confident `other` clears it to nil. An uncertain
      judgment never touches it, and never makes it younger.
    * `latest` — the newest judgment of any outcome, so an uncertain one
      after the accepted label is recorded beside it.

  Each part keeps whichever side is newer by source order, so publications
  arriving in any order converge on the same entry.
  """
  @spec merge_carry(prior :: map(), new :: map()) :: map()
  def merge_carry(prior, new) do
    accepted =
      if is_list(new["accepted_order"]) and
           (not is_list(prior["accepted_order"]) or
              new["accepted_order"] > prior["accepted_order"]),
         do: Map.take(new, ["accepted", "accepted_order"]),
         else: Map.take(prior, ["accepted", "accepted_order"])

    latest =
      if new["order"] > prior["order"],
        do: Map.take(new, ["latest", "order"]),
        else: Map.take(prior, ["latest", "order"])

    Map.merge(accepted, latest)
  end
end
