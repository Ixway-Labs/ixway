defmodule Ixway.Routing.Planner do
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Gateway.CodexAccounts, as: CodexCache

  @moduledoc """
  Durable off-path economic planning. A minute Oban cadence builds ten minutes
  of finite plans, split at every effective price boundary. Each node reloads
  on publication and every thirty seconds to recover missed notifications.
  Declared profiles are configuration, not measured performance claims. Prices
  and source rows remain in the artifact for replay. No provider calls occur.
  """
  use GenServer
  import Ecto.Query
  alias Ixway.Gateway.{Backend, Dispatch, Fallback, FleetDepth, InFlight, Registry, WaitEstimate}
  alias Ixway.Gateway.Routing.{Economic, PlanCache}
  alias Ixway.Gateway.SubscriptionQuota
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.{PriceRow, Table}
  alias Ixway.Repo
  alias Ixway.Routing.{Compiler, Plan, PlanWorker}
  alias Ixway.Subscriptions.Economics

  @topic "ixway:routing:plans"

  @doc "Starts local plan loading and periodic reconciliation."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)
    Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, Table.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, CodexAccounts.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, SubscriptionQuota.topic())
    warm = Application.get_env(:ixway, :warm_caches, true)
    if warm, do: send(self(), :refresh)
    {:ok, %{warm: warm}}
  end

  @doc "Compiles the next ten minutes of plans, splitting intervals at price changes."
  @spec rebuild(DateTime.t()) :: [term()]
  def rebuild(at \\ DateTime.utc_now(:second)) do
    profiles = Settings.value!("routing.profiles")
    start = DateTime.to_unix(at)
    stop = start + 600
    tariffs = price_boundaries(at, DateTime.from_unix!(stop))
    backlog = backlog()

    results =
      for intent <- Registry.intents(), match?({Economic, _}, intent.strategy) do
        bounds = boundaries(intent, tariffs, start, stop)

        segments =
          for [left, right] <- Enum.chunk_every([start | bounds] ++ [stop], 2, 1, :discard) do
            facts =
              Enum.map(
                Fallback.primary_targets(intent),
                &fact(&1, profiles, DateTime.from_unix!(left), intent, backlog)
              )

            Compiler.compile(intent, facts, left, right)
          end

        if Enum.all?(segments, &match?({:ok, _}, &1)) do
          document = %{
            "signature" => Compiler.signature(intent),
            "profiles" => profiles,
            "dispatch" => Settings.value!("routing.dispatch"),
            "segments" => Enum.map(segments, &elem(&1, 1)),
            "valid_from" => start,
            "valid_until" => stop
          }

          Repo.insert(%Plan{
            intent: intent.name,
            document: document,
            valid_until: DateTime.from_unix!(stop)
          })
        else
          {:error, {intent.name, :incomplete_facts}}
        end
      end

    refresh()
    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, :plans_changed)
    results
  end

  @doc "Reloads current plan generations for the local registry and declared profiles."
  @spec refresh() :: :ok
  def refresh do
    current = Map.new(Registry.intents(), &{&1.name, Compiler.signature(&1)})
    profiles = Settings.value!("routing.profiles")

    rows =
      Repo.all(
        from p in Plan,
          where: p.valid_until > ^DateTime.utc_now(),
          distinct: p.intent,
          order_by: [asc: p.intent, desc: p.inserted_at, desc: p.id]
      )

    for row <- rows do
      if row.document["signature"] == current[row.intent] and
           row.document["profiles"] == profiles and
           row.document["dispatch"] == Settings.value!("routing.dispatch") and
           current_prices?(row.document) do
        PlanCache.put(row.intent, row.document)
      else
        PlanCache.delete(row.intent)
      end
    end

    :ok
  end

  @doc "Off-path horizon for batch placement; never stored in the hot-path ETS artifact."
  @spec horizon(map(), DateTime.t(), DateTime.t()) :: [{:ok, map()} | {:error, atom()}]
  def horizon(intent, at, until) do
    profiles = Settings.value!("routing.profiles")
    start = DateTime.to_unix(at)
    stop = min(DateTime.to_unix(until), start + 86_400)
    bounds = boundaries(intent, price_boundaries(at, DateTime.from_unix!(stop)), start, stop)
    # The batch scheduler accounts for durable interval reservations itself.
    # Adding every pending item here would double-charge already placed work
    # and turn a sufficiently large queue into "no feasible window" forever.
    pending = %{}

    if length(bounds) > 512 do
      [{:error, :too_many_windows}]
    else
      for [left, right] <- Enum.chunk_every([start | bounds] ++ [stop], 2, 1, :discard) do
        facts =
          Enum.map(
            Fallback.primary_targets(intent),
            &fact(&1, profiles, DateTime.from_unix!(left), intent, pending)
          )

        Compiler.compile(intent, facts, left, right)
      end
    end
  end

  defp current_prices?(document) do
    Enum.all?(document["segments"], fn segment ->
      at = DateTime.from_unix!(segment["valid_from"])

      Enum.all?(segment["facts"], fn fact ->
        target = %{backend: fact["target"]["backend"], model: fact["target"]["model"]}
        current = prices(target, at)
        account = account_facts(target, at)

        Map.take(
          fact,
          ~w(input_per_mtok output_per_mtok input_price_row output_price_row input_price_provenance output_price_provenance)
        ) == current and fact["codex_revision"] == account["codex_revision"] and
          fact["subscription_revision"] == account["subscription_revision"]
      end)
    end)
  end

  @impl true
  def handle_info(:refresh, state) do
    refresh()
    Process.send_after(self(), :refresh, 30_000)
    {:noreply, state}
  end

  def handle_info(:plans_changed, state) do
    if state.warm, do: refresh()
    {:noreply, state}
  end

  def handle_info({:codex_accounts_changed, _}, state) do
    PlanCache.reset()
    if state.warm, do: Oban.insert(PlanWorker.new(%{}))
    {:noreply, state}
  end

  def handle_info({:subscription_observed, id}, state), do: subscription_changed(id, state)

  def handle_info({:subscription_block, {id, _identity, _until}}, state),
    do: subscription_changed(id, state)

  def handle_info({SettingsCache, _origin, {:changed, key}}, state)
      when key not in ["routing.profiles", "routing.dispatch", "gateway.topology"],
      do: {:noreply, state}

  def handle_info({_source, _origin, _event}, state) do
    PlanCache.reset()
    if state.warm, do: Oban.insert(PlanWorker.new(%{}))
    {:noreply, state}
  end

  defp subscription_changed(id, state) do
    case Registry.backend(id) do
      {:ok, %{subscription: %{"marginal_usd_per_request" => cost}}} when is_number(cost) ->
        affected =
          for %{strategy: {Economic, _}} = intent <- Registry.intents(),
              Enum.any?(intent.targets, &(&1.backend == id)),
              do: intent.name

        Enum.each(affected, &PlanCache.delete/1)
        if state.warm and affected != [], do: Oban.insert(PlanWorker.new(%{}))

      _ ->
        :ok
    end

    {:noreply, state}
  end

  defp price_boundaries(start, stop) do
    Repo.all(
      from p in PriceRow,
        where:
          (p.effective_from > ^start and p.effective_from < ^stop) or
            (p.effective_to > ^start and p.effective_to < ^stop),
        select: {p.effective_from, p.effective_to}
    )
    |> Enum.flat_map(&Tuple.to_list/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&DateTime.to_unix/1)
  end

  defp boundaries(intent, tariffs, start, stop) do
    Fallback.primary_targets(intent)
    |> Enum.uniq_by(& &1.backend)
    |> Enum.flat_map(fn target ->
      case Registry.backend(target.backend) do
        {:ok, backend} -> quota_boundaries(backend)
        :error -> []
      end
    end)
    |> Enum.concat(tariffs)
    |> Enum.filter(&(is_integer(&1) and &1 > start and &1 < stop))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp quota_boundaries(%{codex_account_id: id}) when is_binary(id) do
    case CodexCache.get(id) do
      nil -> []
      snapshot -> Enum.map(Map.get(snapshot.quota, "windows", []), & &1["reset_at"])
    end
  end

  defp quota_boundaries(backend), do: Economics.boundaries(backend)

  defp backlog do
    Repo.all(
      from i in Ixway.Batches.Item,
        join: b in Ixway.Batches.Batch,
        on: b.id == i.batch_id,
        where:
          i.state == "pending" and b.expires_at > ^DateTime.utc_now() and is_nil(b.cancelled_at) and
            (is_nil(i.scheduled_at) or i.scheduled_at <= ^DateTime.utc_now()),
        group_by: i.requested_model,
        select: {i.requested_model, count(i.id)}
    )
    |> Map.new()
  end

  defp fact(target, profiles, at, intent, backlog) do
    profile = Map.get(profiles, Compiler.key(target), %{})

    duration =
      case WaitEstimate.mean_duration_ms(target.backend) do
        :unknown -> Map.get(profile, "ttft_ms", 0) + 2_048_000 / Map.get(profile, "output_tps", 1)
        value -> value
      end

    {:ok, backend} = Registry.backend(target.backend)
    capacity_key = Backend.capacity_key(backend)
    queued = Dispatch.snapshot(capacity_key).queued

    pending =
      Map.get(backlog, target.model, 0) +
        Map.get(backlog, intent.name, 0) / length(Fallback.primary_targets(intent))

    slots =
      case Dispatch.policy(capacity_key) do
        nil -> 1
        policy -> policy["limit"]
      end

    active =
      Registry.backends()
      |> Enum.filter(&(Backend.capacity_key(&1) == capacity_key))
      |> Enum.reduce(0, fn peer, sum ->
        sum + InFlight.depth(peer.id) + FleetDepth.remote_depth(peer.id)
      end)

    ahead = queued + max(active - slots + 1, 0)

    target
    |> cost_fact(profile, at)
    |> Map.merge(%{
      "target" => %{"backend" => target.backend, "model" => target.model},
      "capacity_key" => capacity_key,
      "queue_wait_ms" => ahead * duration / slots,
      "batch_queue_wait_ms" => (ahead + pending) * duration / slots,
      "fleet_active" => active,
      "pending_batch_requests" => pending,
      "queue_source" => "gateway_waiters_fleet_depth_and_durable_pending; equal_share_projection"
    })
  end

  @doc """
  The cost half of a target's plan fact at `at`: its declared Model specs row
  `profile`, its prices (never a hardware amortization) and its ChatGPT
  account's request cost. `Ixway.Routing.Compiler.cost_known?/1` reads it.
  """
  @spec cost_fact(
          target :: %{backend: String.t(), model: String.t()},
          profile :: map(),
          at :: DateTime.t()
        ) :: map()
  def cost_fact(target, profile, at) do
    profile
    |> Map.merge(prices(target, at))
    |> Map.merge(account_facts(target, at))
  end

  defp account_facts(target, at) do
    case Registry.backend(target.backend) do
      {:ok, %{codex_account_id: id}} when is_binary(id) ->
        CodexCache.economic(id, DateTime.to_unix(at))

      {:ok, %{subscription: config} = backend} when is_map(config) ->
        Economics.snapshot(backend, DateTime.to_unix(at))

      _ ->
        %{}
    end
  end

  defp prices(target, at) do
    Enum.reduce(["input", "output"], %{}, fn type, acc ->
      case Table.resolve(target.model, type, at, target.backend) do
        {:ok, price} when price.provenance != "amortized" ->
          acc
          |> Map.put(type <> "_per_mtok", Decimal.to_float(price.usd_per_million))
          |> Map.put(type <> "_price_row", price.row_id)
          |> Map.put(type <> "_price_provenance", price.provenance)

        _unpriced ->
          acc
      end
    end)
  end
end
