defmodule Ixway.Org.WorkforceSnapshots do
  @moduledoc """
  Short-lived results for repeat visits to the organization-wide People page.
  The caller supplies its admitted browser session, read scope and privacy policy.
  Unit and person drills read directly. Directory and disclosure edits invalidate
  every pending and completed entry. A refresh replaces an entry's ticket, so a
  slower previous read cannot overwrite the replacement.
  """
  use GenServer

  alias Ixway.Org
  alias Ixway.Query.ReadPolicy

  @lifetime :timer.seconds(30)
  @max_entries 16
  @max_entry_bytes 2 * 1024 * 1024

  @doc "Starts the node-local cache for organization-wide workforce reports."
  @spec start_link(opts :: term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @doc "Maximum lifetime of a pending or completed read in milliseconds."
  @spec lifetime() :: pos_integer()
  def lifetime, do: @lifetime

  @doc "Returns a cached report and its remaining lifetime or a ticket for the latest read."
  @spec checkout(key :: term(), refresh? :: boolean()) ::
          {:hit, map(), pos_integer()} | {:miss, {term(), reference()}}
  def checkout(key, refresh?), do: GenServer.call(__MODULE__, {:checkout, key, refresh?})

  @doc "Caches a bounded report only while its read ticket is current."
  @spec store(ticket :: {term(), reference()} | nil, result :: map()) :: :ok
  def store(nil, _result), do: :ok

  def store(ticket, result) do
    if :erlang.external_size(result) <= @max_entry_bytes,
      do: GenServer.call(__MODULE__, {:store, ticket, result}),
      else: :ok
  end

  @impl true
  def init(entries) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, Org.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, ReadPolicy.topic())
    Process.send_after(self(), :expire, @lifetime)
    {:ok, entries}
  end

  @impl true
  def handle_call({:checkout, key, refresh?}, _from, entries) do
    now = System.monotonic_time(:millisecond)

    case Map.get(entries, key) do
      %{expires: expires, result: result}
      when expires > now and is_map(result) and not refresh? ->
        {:reply, {:hit, result, expires - now}, entries}

      _ ->
        reference = make_ref()
        entry = %{reference: reference, expires: now + @lifetime, result: nil}
        entries = entries |> Map.delete(key) |> make_room() |> Map.put(key, entry)
        {:reply, {:miss, {key, reference}}, entries}
    end
  end

  def handle_call({:store, {key, reference}, result}, _from, entries) do
    case Map.get(entries, key) do
      %{reference: ^reference} = entry ->
        {:reply, :ok, Map.put(entries, key, %{entry | result: result})}

      _ ->
        {:reply, :ok, entries}
    end
  end

  @impl true
  def handle_info(:expire, entries) do
    now = System.monotonic_time(:millisecond)
    Process.send_after(self(), :expire, @lifetime)
    {:noreply, Map.reject(entries, fn {_key, entry} -> entry.expires <= now end)}
  end

  def handle_info(_directory_or_policy_changed, _entries), do: {:noreply, %{}}

  defp make_room(entries) when map_size(entries) < @max_entries, do: entries

  defp make_room(entries) do
    {oldest, _} = Enum.min_by(entries, fn {_key, entry} -> entry.expires end)
    Map.delete(entries, oldest)
  end
end
