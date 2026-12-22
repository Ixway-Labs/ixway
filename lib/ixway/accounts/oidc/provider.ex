defmodule Ixway.Accounts.OIDC.Provider do
  @moduledoc """
  Optional discovery worker, started after installation identity has been checked.

  An unreachable issuer must not reach the application supervisor. Discovery
  and key loads retry with backoff inside the worker, keeping the last good
  configuration, and before the first load `OIDC.provider_ready?/0` is false,
  so sign-in answers that discovery is unavailable. This keeper owns the
  worker and restarts it after a delay if it exits anyway. Local password
  sign-in and the recovery owner do not depend on it.
  """
  use GenServer
  require Logger
  alias Ixway.Accounts.OIDC
  alias Oidcc.ProviderConfiguration.Worker

  @restart_min_ms 1_000
  @restart_max_ms 30_000
  @worker_shutdown_ms 2_000

  @doc "Records that this worker lifetime has seen a redirect or authenticated callback."
  @spec observed(event :: :redirect | :authenticated_callback) :: :ok
  def observed(:redirect), do: mark(1)
  def observed(:authenticated_callback), do: mark(2)

  @doc "Returns the two flow indicators without identifying an account or login attempt."
  @spec observations() :: %{
          redirect_observed: boolean(),
          authenticated_callback_observed: boolean()
        }
  def observations do
    case :persistent_term.get({__MODULE__, :checks}, nil) do
      nil ->
        %{redirect_observed: false, authenticated_callback_observed: false}

      ref ->
        %{
          redirect_observed: :atomics.get(ref, 1) == 1,
          authenticated_callback_observed: :atomics.get(ref, 2) == 1
        }
    end
  end

  defp mark(index) do
    case :persistent_term.get({__MODULE__, :checks}, nil) do
      nil -> :ok
      ref -> :atomics.put(ref, index, 1)
    end
  end

  # The keeper's own shutdown allowance covers the worker's bounded stop.
  @spec child_spec(opts :: keyword()) :: Supervisor.child_spec()
  def child_spec(_opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [[]]},
      shutdown: @worker_shutdown_ms + 1_000
    }
  end

  @doc "Starts the discovery supervisor process only when OpenID Connect is enabled."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(_opts) do
    if OIDC.enabled?() do
      # Two node-local flags for the current worker lifetime. No per-person or
      # per-attempt data is needed to distinguish discovery from an exercised flow.
      :persistent_term.put({__MODULE__, :checks}, :atomics.new(2, []))
      GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
    else
      :ignore
    end
  end

  @impl GenServer
  def init(:ok) do
    Process.flag(:trap_exit, true)
    {:ok, start_worker(%{worker: nil, started: nil, delay: @restart_min_ms})}
  end

  @impl GenServer
  def handle_info({:EXIT, pid, reason}, %{worker: pid} = state) do
    Logger.error("OIDC discovery worker exited: #{inspect(reason)}")
    {:noreply, retry(state)}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(:restart, state), do: {:noreply, start_worker(state)}

  # A linked worker would otherwise receive the keeper's exit signal only after
  # the keeper is gone, leaving `:ixway_oidc` and its cached configuration
  # visible to `OIDC.provider_ready?/0` for a moment. Stop it and wait, so the
  # worker's name and configuration go before the keeper reports it stopped.
  @impl GenServer
  def terminate(_reason, %{worker: pid}) when is_pid(pid), do: stop_worker(pid)
  def terminate(_reason, _state), do: :ok

  defp stop_worker(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :shutdown)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      @worker_shutdown_ms ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
        end
    end
  end

  defp start_worker(state) do
    config = OIDC.config()

    # oidcc's default backoff stops the worker on the first failed load.
    case Worker.start_link(%{
           name: :ixway_oidc,
           issuer: config[:issuer],
           provider_configuration_opts: config[:discovery_options] || %{},
           backoff_type: :random_exponential,
           backoff_min: @restart_min_ms,
           backoff_max: @restart_max_ms
         }) do
      {:ok, pid} ->
        %{state | worker: pid, started: System.monotonic_time(:millisecond)}

      {:error, reason} ->
        Logger.error("OIDC discovery worker did not start: #{inspect(reason)}")
        retry(state)
    end
  end

  # A worker that ran longer than the longest delay starts the delays over.
  defp retry(state) do
    lived = state.started && System.monotonic_time(:millisecond) - state.started
    delay = if lived && lived > @restart_max_ms, do: @restart_min_ms, else: state.delay
    Process.send_after(self(), :restart, delay)
    %{state | worker: nil, started: nil, delay: min(delay * 2, @restart_max_ms)}
  end
end
