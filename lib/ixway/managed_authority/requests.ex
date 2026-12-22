defmodule Ixway.ManagedAuthority.Requests do
  @moduledoc """
  Managed requests retain a finite admission snapshot. Explicit observed
  security revocation cancels affected work; lease expiry alone does not.
  References isolate cancellation from later keep-alive requests on the same pid.
  """
  use GenServer
  alias Ixway.Egress.Pump
  alias Ixway.ManagedAuthority
  @table __MODULE__
  @max_duration_ms 900_000

  @doc "Starts the node-local registry of managed requests subject to revocation."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Registers a managed request before rechecking authority and bounds the callback by its request deadline."
  @spec run(key :: Ixway.Gateway.Key.t(), fun :: (-> value)) ::
          {:ok, value} | :error | {:error, :authority_unavailable}
        when value: var
  def run(key, fun) do
    if ManagedAuthority.managed?(), do: run_managed(key, fun), else: {:ok, fun.()}
  end

  defp run_managed(key, fun) do
    case {Process.whereis(ManagedAuthority), Process.whereis(__MODULE__)} do
      {authority, registry} when is_pid(authority) and is_pid(registry) ->
        watches = {Process.monitor(authority), Process.monitor(registry)}

        try do
          run_watched(key, fun, watches)
        after
          for watch <- Tuple.to_list(watches), do: Process.demonitor(watch, [:flush])
        end

      _ ->
        {:error, :authority_unavailable}
    end
  end

  defp run_watched(key, fun, watches) do
    reference = make_ref()

    try do
      # Register before rechecking to close admission's race with a revoke scan.
      with :ok <- register(reference, key),
           {:ok, _} <- ManagedAuthority.authorize_key(key),
           {:ok, timeout} <- request_timeout() do
        timer =
          Process.send_after(
            self(),
            {:ixway_pump_cut, reference, :request_deadline},
            timeout
          )

        try do
          {:ok, Pump.with_scope(reference, fun, watches)}
        after
          Process.cancel_timer(timer)
        end
      end
    after
      delete(reference)
      GenServer.cast(__MODULE__, {:leave, reference})
    end
  end

  defp register(reference, key) do
    :ets.insert(@table, {reference, self(), key})
    GenServer.cast(__MODULE__, {:watch, reference, self()})
    :ok
  rescue
    ArgumentError -> {:error, :authority_unavailable}
  end

  defp delete(reference) do
    :ets.delete(@table, reference)
  rescue
    ArgumentError -> :ok
  end

  defp request_timeout do
    value = Application.get_env(:ixway, __MODULE__, [])[:max_duration_ms] || @max_duration_ms

    if is_integer(value) and value in 1..@max_duration_ms,
      do: {:ok, value},
      else: {:error, :authority_unavailable}
  end

  @doc false
  @spec cancel_denied(snapshot :: map()) :: :ok
  def cancel_denied(snapshot) do
    for {ref, pid, key} <- :ets.tab2list(@table), denied?(snapshot, key) do
      Pump.cut(pid, ref, :authority_revoked)
    end

    :ok
  end

  defp denied?(%{security_eligible: false}, _), do: true
  defp denied?(_snapshot, %{custody_kind: "system"}), do: false

  defp denied?(snapshot, key) do
    id =
      if key.custody_kind == "personal",
        do: key.owner_user_id,
        else: key.service_custodian_user_id

    case snapshot.members[id] do
      %{"eligible" => true, "membership_generation" => generation} ->
        generation != key.authority_generation

      _ ->
        true
    end
  end

  @doc "Signals a cutoff to requests owned or held in service custody by the revoked user."
  @spec revoke(id :: Ecto.UUID.t()) :: :ok
  def revoke(id) do
    for {ref, pid, key} <- :ets.tab2list(@table),
        id in [key.owner_user_id, key.service_custodian_user_id] do
      Pump.cut(pid, ref, :authority_revoked)
    end

    :ok
  end

  @impl true
  def init(_) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{requests: %{}, monitors: %{}}}
  end

  @impl true
  def handle_cast({:watch, ref, pid}, state) do
    if :ets.member(@table, ref) do
      monitor = Process.monitor(pid)

      {:noreply,
       %{
         state
         | requests: Map.put(state.requests, ref, monitor),
           monitors: Map.put(state.monitors, monitor, ref)
       }}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:leave, ref}, state), do: {:noreply, release(state, ref)}

  @impl true
  def handle_info({:DOWN, monitor, :process, _, _}, state),
    do: {:noreply, release(state, state.monitors[monitor])}

  defp release(state, nil), do: state

  defp release(state, ref) do
    :ets.delete(@table, ref)
    {monitor, requests} = Map.pop(state.requests, ref)
    if monitor, do: Process.demonitor(monitor, [:flush])
    %{state | requests: requests, monitors: Map.delete(state.monitors, monitor)}
  end
end
