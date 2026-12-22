defmodule Ixway.Billing.Projector do
  @moduledoc "Boot, broadcast and periodic projection of approved financial documents into ETS."
  use GenServer
  import Ecto.Query
  require Logger
  alias Ixway.Billing.{Document, Event, Governance}
  alias Ixway.Gateway.BillingPolicy
  alias Ixway.Repo

  @doc "Starts the named subscriber that keeps the financial policy cache current."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Loads active documents, checks approval evidence and publishes the current billing policy."
  @spec refresh() :: :ok
  def refresh do
    docs =
      Repo.all(
        from d in Document, where: d.state == "active" and d.kind in ["tariff", "agreement"]
      )

    # One query for all approval evidence, independent of the number of scopes.
    ids = Enum.map(docs, & &1.id)

    approvals =
      Repo.all(
        from e in Event,
          where: e.document_id in ^ids and e.action in ["customer_approve", "platform_approve"]
      )
      |> Enum.group_by(& &1.document_id)

    docs = Enum.filter(docs, &Governance.approvals_valid?(&1, approvals[&1.id] || []))

    scopes =
      Enum.group_by(docs, & &1.scope_id)
      |> Map.new(fn {scope, docs} ->
        tariffs = docs |> Enum.filter(&(&1.kind == "tariff"))
        agreements = Enum.filter(docs, &(&1.kind == "agreement"))

        {scope,
         %{
           "tariffs" => Map.new(tariffs, &{&1.subject, &1.body["tariff"]}),
           "documents" => Map.new(tariffs, &{&1.subject, Governance.snapshot(&1)}),
           "agreements" => Enum.map(agreements, &Governance.snapshot/1)
         }}
      end)

    BillingPolicy.replace(scopes)
  end

  @impl true
  def init(_) do
    enabled = Application.get_env(:ixway, :warm_caches, true)
    Phoenix.PubSub.subscribe(Ixway.PubSub, Governance.topic())

    if enabled do
      refresh_safe()
      Process.send_after(self(), :sweep, 30_000)
    end

    {:ok, enabled}
  end

  @impl true
  def handle_info(:sweep, true) do
    refresh_safe()
    Process.send_after(self(), :sweep, 30_000)
    {:noreply, true}
  end

  def handle_info(:billing_changed, true) do
    refresh_safe()
    {:noreply, true}
  end

  def handle_info(_, state), do: {:noreply, state}

  @doc "Attempts a refresh and lets the last approved projection expire if the read fails."
  @spec refresh_safe() :: :ok
  def refresh_safe do
    refresh()
  rescue
    _ ->
      Logger.warning(
        "Financial projection unavailable; approved snapshot expires after 90 seconds"
      )
  end
end
