defmodule Ixway.Subscriptions.Projector do
  @moduledoc "Background quota projection, durable failure reconciliation and missed-message repair."
  use GenServer
  require Logger
  alias Ixway.Gateway.SubscriptionQuota

  @doc "Starts the subscriber that reconciles local quota projections with durable observations."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  @impl true
  def init(_) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, SubscriptionQuota.topic())
    warm = Application.get_env(:ixway, :warm_caches, true)
    if warm, do: send(self(), :refresh)
    {:ok, warm}
  end

  @impl true
  def handle_info(:refresh, warm) do
    if warm, do: reconcile(&Ixway.Subscriptions.warm/0)
    Process.send_after(self(), :refresh, 30_000)
    {:noreply, warm}
  end

  def handle_info({:subscription_observed, id}, warm) do
    if warm, do: reconcile(fn -> Ixway.Subscriptions.refresh(id) end)
    {:noreply, warm}
  end

  def handle_info({:subscription_block, event}, warm) do
    if warm, do: reconcile(fn -> Ixway.Subscriptions.persist_block(event) end)
    {:noreply, warm}
  end

  defp reconcile(fun) do
    fun.()
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "Subscription projection unavailable; existing quota snapshots retain their expiry"
      )
  end
end
