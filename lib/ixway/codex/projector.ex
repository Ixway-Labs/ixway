defmodule Ixway.Codex.Projector do
  alias Ixway.Codex.{Accounts, Worker}
  @moduledoc "Off-path account cache projection with a periodic missed-notification repair."
  use GenServer
  @doc "Starts the named subscriber that repairs the account cache and queues reset requests."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, Accounts.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, "ixway:codex:blocks")
    warm = Application.get_env(:ixway, :warm_caches, true)
    if warm, do: send(self(), :refresh)
    {:ok, warm}
  end

  @impl true
  def handle_info(:refresh, warm) do
    if warm, do: Accounts.warm()
    Process.send_after(self(), :refresh, 30_000)
    {:noreply, warm}
  end

  def handle_info({:codex_accounts_changed, _}, warm) do
    if warm, do: Accounts.warm()
    {:noreply, warm}
  end

  def handle_info({:codex_reset_demand, id, demand}, warm) do
    if warm, do: Oban.insert(Worker.new(%{"account_id" => id, "reset_demand" => demand}))
    {:noreply, warm}
  end

  def handle_info({:codex_block, {{id, revision}, status}}, warm) do
    if warm, do: Accounts.report_failure(id, revision, status)
    {:noreply, warm}
  end
end
