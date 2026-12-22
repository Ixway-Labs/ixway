defmodule Ixway.Routing.Allocation do
  @moduledoc """
  Per-node background allocation heartbeat. Postgres row locks serialize
  concurrent coordinators; no elected singleton or request-path database call.
  Each VM incarnation is a distinct owner. An unreachable old incarnation's
  capacity is quarantined, not reissued on lease expiry or node-name reuse.

  Local grants expire ten seconds after the heartbeat STARTED, not when a slow
  response arrived. Every accepted fence updates the admission CAS row itself.
  Polling every second supplies demand, drains reductions and renews live grants.
  Dynamic mode is opt-in per backend; mode changes require a drained rollout.
  """
  use GenServer
  alias Ixway.Gateway.Dispatch
  alias Ixway.Operator.Settings
  alias Ixway.Repo
  alias Ixway.Routing.{Allocator, ControlState}

  @doc "Starts periodic demand reports and grant renewal for this VM."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    owner =
      :persistent_term.get(__MODULE__, nil) ||
        Atom.to_string(node()) <> "/" <> Ecto.UUID.generate()

    :persistent_term.put(__MODULE__, owner)
    if Application.get_env(:ixway, :warm_caches, true), do: send(self(), :tick)
    {:ok, owner}
  end

  @impl true
  def handle_info(:tick, owner) do
    safe_tick(owner)
    Process.send_after(self(), :tick, 1000)
    {:noreply, owner}
  end

  defp safe_tick(owner) do
    tick(owner)
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      :telemetry.execute([:ixway, :routing, :allocation], %{count: 1}, %{
        status: :database_unavailable
      })

      :ok
  end

  @doc "Run a background heartbeat; exposed for deterministic integration tests."
  @spec tick(String.t()) :: :ok
  def tick(owner) do
    for {backend, config} <- Settings.value!("routing.dispatch"), config["dynamic"] == true do
      started = System.monotonic_time(:millisecond)
      snapshot = Dispatch.allocation_snapshot(backend)

      report = %{
        "active" => snapshot.active,
        "queued" => snapshot.queued,
        "demand" => snapshot.demand,
        "revision" => snapshot.revision
      }

      case heartbeat(backend, owner, report) do
        {:ok, %{grant: grant, config: authoritative}} when authoritative == config ->
          Dispatch.install_grant(
            backend,
            config,
            grant["revision"],
            grant["limit"],
            started + 10_000
          )

        _ ->
          :ok
      end
    end

    :ok
  end

  @doc "Serializes an owner’s report against the backend’s current dispatch budget and fence state."
  @spec heartbeat(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def heartbeat(backend, owner, report) do
    ControlState.transact("allocation:" <> backend, fn state ->
      # Read authoritative policy, never the calling node's eventually-consistent
      # settings cache. A stale node cannot enlarge the shared pool.
      config = Settings.current_values(["routing.dispatch"])["routing.dispatch"][backend]
      if is_nil(config) or config["dynamic"] != true, do: Repo.rollback(:disabled)

      %{rows: [[now]]} =
        Repo.query!("SELECT floor(extract(epoch from clock_timestamp()) * 1000)::bigint")

      if get_in(state, ["owners", owner, "fenced"]) == true,
        do: Repo.rollback(:incarnation_fenced)

      owners = Allocator.step(state["owners"] || %{}, owner, report, config["limit"], now)
      {%{"owners" => owners}, %{grant: owners[owner], config: config}}
    end)
  end
end
