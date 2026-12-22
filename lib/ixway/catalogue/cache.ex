defmodule Ixway.Catalogue.Cache do
  @moduledoc """
  Installs a verified catalogue and provider-list evidence on each gateway.
  The periodic read also covers a missed publication or a peer rejoining.
  """
  use GenServer

  alias Ixway.Catalogue.{Availability, Snapshots}
  alias Ixway.Gateway.Registry

  @doc "Starts the node's catalogue and provider-list refresher."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc "Waits for this node to install the latest verified catalogue and provider evidence."
  @spec refresh() :: :ok | {:error, term()}
  def refresh, do: GenServer.call(__MODULE__, :refresh, :infinity)

  @impl true
  def init(_) do
    if Application.get_env(:ixway, :warm_caches, true) do
      schedule()
      {_result, revision} = load(nil, false)
      {:ok, revision}
    else
      {:ok, nil}
    end
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    {result, revision} = load(state, true)
    {:reply, result, revision}
  end

  @impl true
  def handle_info(:sweep, state) do
    {_, revision} = load(state, true)
    schedule()
    {:noreply, revision}
  end

  defp load(state, publish?) do
    lists = Availability.read()
    # Tickets fence late discoveries but do not change routing.
    evidence =
      Map.new(lists, fn {id, entry} ->
        {id, Map.take(entry, ["identity", "models", "snapshot", "exceptions"])}
      end)

    Availability.install(evidence)
    result = Snapshots.install()

    accounts =
      if publish? do
        for backend <- Registry.backends(),
            Map.has_key?(evidence, backend.id),
            into: %{},
            do: {backend.id, Availability.identity(backend)}
      else
        %{}
      end

    revision = {LLMDB.epoch(), evidence, accounts, Date.utc_today()}
    if publish? and revision != state, do: Registry.refresh_catalogue()
    {result, revision}
  rescue
    # Keep the published routing snapshot while Postgres is unavailable. The
    # scheduled sweep retries, and price writers receive an explicit refusal.
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {{:error, :catalogue_store_unavailable}, state}
  end

  defp schedule, do: Process.send_after(self(), :sweep, :timer.minutes(1))
end
