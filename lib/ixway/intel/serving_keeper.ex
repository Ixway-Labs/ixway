defmodule Ixway.Intel.ServingKeeper do
  @moduledoc """
  Starts — and keeps trying to start — the named `Nx.Serving` without ever
  letting model trouble near the root supervisor.

  The failure this shape exists for: first boot fetches weights over the
  network. Under a plain supervised child a dead registry or a typo'd
  revision crash-loops the child, burns the root's restart intensity, and
  takes the *proxy* down — a model problem becoming a gateway outage, the
  exact inversion of "never on the request path". So:

  * the build (download + load) runs in a supervised `Task` off this
    process, and a failure schedules a retry with doubling backoff instead
    of crashing anything;
  * the serving itself starts `:temporary` under the `DynamicSupervisor` —
    the keeper monitors it and rebuilds on `:DOWN`, so no crash ever
    propagates upward, and a persistently broken model converges on a quiet
    retry loop while the gateway serves traffic.

  Consumers meanwhile get `{:error, :serving_unavailable}` from the
  embedder, which the intel worker snoozes on — nothing is lost, work waits.
  """

  use GenServer

  require Logger

  alias Ixway.Intel

  @initial_backoff_ms 5_000
  @max_backoff_ms 600_000

  @doc "Starts the supervisor child that brings up the named serving and retries failed starts."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(_opts) do
    if Intel.embedder() == Ixway.Intel.Embedder.Serving and Intel.serve?(),
      do: send(self(), :build)

    {:ok, %{backoff: @initial_backoff_ms, build: nil, serving: nil}}
  end

  @impl GenServer
  def handle_info(:build, state) do
    task = Task.Supervisor.async_nolink(Ixway.Intel.TaskSupervisor, &Intel.Serving.build/0)
    {:noreply, %{state | build: task.ref}}
  end

  # The build task's reply. Starting the serving compiles the XLA
  # executables, so this call blocks the keeper for a while — the keeper has
  # nothing better to do.
  def handle_info({ref, serving}, %{build: ref} = state) do
    Process.demonitor(ref, [:flush])

    child =
      Supervisor.child_spec({Nx.Serving, Intel.Serving.child_opts(serving)}, restart: :temporary)

    case DynamicSupervisor.start_child(Ixway.Intel.ServingSupervisor, child) do
      {:ok, pid} ->
        {:noreply, adopt(state, pid)}

      # The keeper died and was restarted beside a serving that did not: the
      # supervisor is this process's *sibling*, so a one_for_one restart
      # brings back only the keeper while the old serving keeps its
      # registered name. Adopting it — rather than treating the name clash as
      # a failure — is what stops a rebuild loop that would reload the model
      # from disk every backoff period for as long as the healthy serving
      # lived, reporting failure the whole time while embeds succeeded.
      {:error, {:already_started, pid}} ->
        {:noreply, adopt(state, pid)}

      {:error, reason} ->
        {:noreply, retry(state, {:start_failed, reason})}
    end
  end

  # The build task died (bad revision, no network and no cache, OOM).
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{build: ref} = state) do
    {:noreply, retry(state, {:build_failed, reason})}
  end

  # The running serving died; rebuild from scratch after backoff.
  def handle_info({:DOWN, _ref, :process, pid, reason}, %{serving: pid} = state) do
    {:noreply, retry(%{state | serving: nil}, {:serving_down, reason})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp adopt(state, pid) do
    Process.monitor(pid)
    :telemetry.execute([:ixway, :intel, :serving_up], %{count: 1}, %{})
    %{state | build: nil, serving: pid, backoff: @initial_backoff_ms}
  end

  defp retry(state, reason) do
    :telemetry.execute([:ixway, :intel, :serving_failed], %{count: 1}, %{reason: reason})

    Logger.warning(
      "intel serving unavailable (#{inspect(reason)}); retrying in #{state.backoff}ms"
    )

    Process.send_after(self(), :build, state.backoff)
    %{state | build: nil, backoff: min(state.backoff * 2, @max_backoff_ms)}
  end
end
