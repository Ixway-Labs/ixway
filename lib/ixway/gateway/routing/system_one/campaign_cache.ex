defmodule Ixway.Gateway.Routing.SystemOne.CampaignCache do
  @moduledoc "Expiring, node-local campaign snapshots. Reads never wait or touch the database."
  use GenServer
  @table :ixway_system_one_campaigns
  @lease_ms 30_000

  @doc "Starts the local owner of the leased campaign table."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc "Finds a campaign by intent while its local lease remains valid."
  @spec lookup(String.t()) :: {:ok, map()} | :none
  def lookup(intent) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, intent) do
      [{^intent, campaign, until}] when until > now -> {:ok, campaign}
      _ -> :none
    end
  rescue
    ArgumentError -> :none
  end

  @doc "Withdraws old campaigns before publishing the new set under one lease deadline."
  @spec replace([map()]) :: :ok
  def replace(rows), do: GenServer.call(__MODULE__, {:replace, rows})

  @impl true
  def handle_call({:replace, rows}, _, state) do
    until = System.monotonic_time(:millisecond) + @lease_ms
    # A single snapshot refresh is serialized by Campaigns; remove withdrawn
    # entries before publishing the newly leased bounded set.
    :ets.delete_all_objects(@table)
    :ets.insert(@table, Enum.map(rows, &{&1.intent, &1, until}))
    {:reply, :ok, state}
  end
end
