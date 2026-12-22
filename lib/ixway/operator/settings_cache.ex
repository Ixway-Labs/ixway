defmodule Ixway.Operator.SettingsCache do
  @moduledoc """
  Boot-warmed ETS owner and cluster coherence for operator settings.

  Reconciliation compares one database snapshot with the cache, then reloads
  only changed keys under their writer locks. Snapshot values never become
  cache authority: a concurrent edit or reset is re-read before publication.
  Unchanged sweeps need one query and take no edit locks.
  """
  use GenServer
  require Logger
  alias Ixway.Gateway.Routing.PlanCache

  alias Ixway.Operator.{Setting, Settings}
  alias Ixway.Query.ReadPolicy
  alias Ixway.Repo

  @table :ixway_operator_settings
  @dispatch "routing.dispatch"
  @topic "ixway:operator:settings:effective"
  @reconcile_ms 15_000

  @doc "Starts the settings table owner and subscribes it to committed changes."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns the name of the local operator settings table."
  @spec table() :: atom()
  def table, do: @table

  @doc false
  @spec stored(key :: String.t()) :: [{String.t(), map()}]
  def stored(key) do
    case :ets.lookup(@table, key) do
      [{@dispatch, value, _generation}] -> [{@dispatch, value}]
      rows -> rows
    end
  rescue
    ArgumentError -> []
  end

  @doc """
  Reads one stored dispatch policy, with an optional resource-group membership check.

  The group and member checks see one document generation. A reader that races
  publication can fall back to the current document if its rows were retired.
  """
  @spec dispatch_policy(resource :: String.t(), members :: [String.t()]) ::
          map() | :member_configured | nil
  def dispatch_policy(resource, members \\ []) do
    case dispatch_generation() do
      nil ->
        dispatch_document(resource, members)

      generation ->
        lookup = &:ets.lookup_element(@table, {@dispatch, generation, &1}, 2, nil)
        policy = lookup.(resource) || member_policy(members, lookup)

        if generation == dispatch_generation(),
          do: policy,
          else: dispatch_document(resource, members)
    end
  rescue
    ArgumentError -> dispatch_document(resource, members)
  end

  defp dispatch_document(resource, members) do
    case stored(@dispatch) do
      [{@dispatch, %{"value" => policies}}] ->
        policies[resource] || member_policy(members, &policies[&1])

      [] ->
        nil
    end
  end

  defp member_policy(members, lookup) do
    if Enum.any?(members, lookup), do: :member_configured
  end

  defp dispatch_generation do
    :ets.lookup_element(@table, @dispatch, 3, nil)
  rescue
    ArgumentError -> nil
  end

  @doc "Returns the PubSub topic used to announce setting changes."
  @spec topic() :: String.t()
  def topic, do: @topic

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    if Application.get_env(:ixway, :warm_caches, true), do: warm()
    Phoenix.PubSub.subscribe(Ixway.PubSub, Settings.topic())
    schedule_reconcile()
    {:ok, %{}}
  end

  @impl true
  def handle_info({Settings, origin, {event, key}}, state) when event in [:updated, :reset] do
    if origin != node(), do: Settings.refresh_current(key)
    {:noreply, state}
  end

  def handle_info(:reconcile, state) do
    try do
      reconcile()
    rescue
      error in [Postgrex.Error, DBConnection.ConnectionError] ->
        Logger.warning("Operator setting reconciliation failed: #{Exception.message(error)}")
    after
      schedule_reconcile()
    end

    {:noreply, state}
  end

  @doc "Reload committed settings after a missed notification, without clearing current cache authority."
  @spec reconcile() :: :ok
  def reconcile do
    stored = Repo.all(Setting) |> Map.new(&{&1.key, &1.value})

    for key <- Settings.keys(),
        cached = stored(key),
        expected = stored_entry(stored, key),
        cached != expected do
      # The snapshot only finds candidates. Reload under the existing writer
      # locks so a late sweep cannot reinstall an older edit or reset.
      Settings.refresh_current(key)
    end

    :ok
  end

  defp stored_entry(stored, key) do
    case Map.fetch(stored, key) do
      {:ok, value} -> [{key, value}]
      :error -> []
    end
  end

  defp schedule_reconcile do
    if Application.get_env(:ixway, :warm_caches, true),
      do: Process.send_after(self(), :reconcile, @reconcile_ms)
  end

  @doc false
  @spec warm() :: :ok
  def warm do
    :ets.delete_all_objects(@table)
    Enum.each(Repo.all(Setting), &put/1)
    :ok
  end

  @doc false
  @spec refresh(key :: String.t()) :: :ok
  def refresh(key) do
    case Repo.get(Setting, key) do
      nil ->
        if stored(key) != [], do: delete(key)

      setting ->
        if stored(key) != [{key, setting.value}], do: put(setting)
    end

    :ok
  end

  @doc false
  @spec put(setting :: Setting.t()) :: :ok
  def put(%Setting{key: @dispatch, value: %{"value" => policies} = value})
      when is_map(policies) do
    invalidate_routing(@dispatch)
    generation = System.unique_integer([:positive])
    rows = for {resource, config} <- policies, do: {{@dispatch, generation, resource}, config}

    :ets.insert(@table, [
      {@dispatch, value, generation},
      {{@dispatch, generation}, :generation} | rows
    ])

    prune_dispatch_generations()
  end

  def put(%Setting{key: key, value: value}) do
    invalidate_routing(key)
    :ets.insert(@table, {key, value})
    :ok
  end

  @doc false
  @spec delete(key :: String.t()) :: :ok
  def delete(@dispatch) do
    invalidate_routing(@dispatch)
    :ets.delete(@table, @dispatch)
    prune_dispatch_generations()
  end

  def delete(key) do
    invalidate_routing(key)
    :ets.delete(@table, key)
    :ok
  end

  # Each generation is published once, in the same atomic insert as the raw
  # setting. Of the generations observed here, only the one still current can
  # be read by new callers. A concurrent publication can only retire more.
  defp prune_dispatch_generations do
    generations = :ets.select(@table, [{{{@dispatch, :"$1"}, :generation}, [], [:"$1"]}])
    current = dispatch_generation()

    for retired <- generations, retired != current do
      :ets.select_delete(@table, [{{{@dispatch, retired, :_}, :_}, [], [true]}])
      :ets.delete(@table, {@dispatch, retired})
    end

    :ok
  end

  @doc false
  @spec broadcast(key :: String.t()) :: :ok
  def broadcast(key) do
    message = {__MODULE__, node(), {:changed, key}}
    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, message)

    if key in ReadPolicy.keys(),
      do: Phoenix.PubSub.broadcast(Ixway.PubSub, ReadPolicy.topic(), message)

    :ok
  end

  defp invalidate_routing(key)
       when key in ["routing.profiles", "routing.dispatch", "gateway.topology"],
       do: PlanCache.reset()

  defp invalidate_routing(_key), do: :ok
end
