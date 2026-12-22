defmodule Ixway.Org.RoutingPolicy.Projector do
  @moduledoc """
  Keeps this node's `Ixway.Gateway.RoutingPolicy` table coherent with the org
  model: boot-warm, event-applied, sweep-bounded (ADR-0086 decision 4) — the
  local-snapshot contract `Ixway.Gateway.KeyCache` satisfies for keys. It projects
  projects' built routing profiles into the registry on the same triggers
  (`Ixway.Execution.ProjectProfiles.warm/0`, ADR-0250), and a project change
  (`{:project_changed, id}` on `"ixway:projects"`) is one of them.

  ## Three triggers, one projection

  * **Boot.** A `handle_continue` warm, tolerant of a down database: a
    failure logs and the table stays empty, which is the OSS default — no
    principal or unit carries a default and nothing changes.
  * **Events.** Every mutating function in `Ixway.Org` broadcasts
    `{Ixway.Org, node(), {:changed, kind, id}}` after its write commits, and
    `Ixway.Gateway.Keys` already broadcasts `key_updated`/`key_revoked`. Both
    are handled from *any* node, the local one included: unlike `KeyCache`'s
    remote-only filter, a local org mutation did not update this table on its
    way past, so it needs applying here too. A burst coalesces behind one
    100ms timer, and every node re-projects from Postgres itself — the map is
    never shipped over PubSub, because the model is the truth and a
    projection of it is not.
  * **Sweep.** Sixty seconds plus jitter, the order `KeyCache` uses, bounding
    the two changes no event covers: an effective-dated membership crossing
    its `valid_from` or `valid_until` with nothing written, and a dev-env
    `mix` task — a second node — writing the org tables and exiting.

  The projection's Postgres work always runs in its own task, monitored and
  unlinked, so a slow database never blocks event handling and a crash
  re-arms rather than kills. A trigger arriving while one is in flight sets
  `rerun?` instead of queueing a second, so the work can never queue behind
  itself and can never be lost either.

  ## Off in the test environment

  Under `warm_caches: false` neither the warm, the events nor the sweep run,
  because the SQL sandbox forbids a query outside a checkout. A test fills
  the table through `Ixway.Gateway.RoutingPolicy.replace_all/1`, or projects
  inside its own sandbox, or starts this process with `events: true` /
  `sweep: true` to opt in explicitly.
  """

  use GenServer

  alias Ixway.Execution.ProjectProfiles
  alias Ixway.Gateway.Keys
  alias Ixway.Org
  alias Ixway.Org.RoutingPolicy

  @sweep_interval :timer.seconds(60)
  @coalesce_ms 100

  @doc "Starts the node’s routing policy projector and subscribes it to directory and key changes."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {server_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, Keyword.put_new(server_opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    warm? = Application.get_env(:ixway, :warm_caches, true)

    Phoenix.PubSub.subscribe(Ixway.PubSub, Org.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, Keys.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, "ixway:projects")

    state = %{
      events?: Keyword.get(opts, :events, warm?),
      pending: nil,
      task_ref: nil,
      rerun?: false
    }

    state = if Keyword.get(opts, :sweep, warm?), do: schedule_sweep(state), else: state

    if warm?, do: {:ok, state, {:continue, :warm}}, else: {:ok, state}
  end

  @impl true
  def handle_continue(:warm, state), do: {:noreply, start_project(state)}

  @impl true
  def handle_info({Org, _origin, {:changed, _kind, _id}}, state),
    do: {:noreply, coalesce(state)}

  # Keyed by key id, so a mint or a revocation changes the map as surely as a
  # membership does.
  def handle_info({Keys, _origin, _message}, state), do: {:noreply, coalesce(state)}

  # A project's default, envelope or built profiles changed (ADR-0250).
  def handle_info({:project_changed, _project_id}, state), do: {:noreply, coalesce(state)}

  def handle_info(:reproject, state), do: {:noreply, start_project(%{state | pending: nil})}

  # The timer re-arms itself rather than waiting on the task's :DOWN: the
  # in-flight guard in `start_project/1` is what prevents self-queueing, so
  # the sweep's cadence stays independent of how long one projection takes.
  def handle_info(:sweep, state), do: {:noreply, state |> sweep_project() |> schedule_sweep()}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task_ref: ref} = state) do
    state = %{state | task_ref: nil}

    if state.rerun?,
      do: {:noreply, start_project(%{state | rerun?: false})},
      else: {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp coalesce(%{events?: false} = state), do: state
  defp coalesce(%{pending: ref} = state) when is_reference(ref), do: state

  defp coalesce(state),
    do: %{state | pending: Process.send_after(self(), :reproject, @coalesce_ms)}

  # A sweep is a backstop, not an event: it exists for the effective-dated
  # changes nothing announces. If a projection is already in flight the sweep
  # has nothing to add, and setting `rerun?` here is how a slow database turns
  # into a spin — every tick lands on a running task and every completion
  # starts the next, scanning back to back forever against the database that
  # was already slow enough to cause it. Skipping keeps the timer's cadence
  # and cannot stall, because the chain re-arms itself either way.
  defp sweep_project(%{task_ref: ref} = state) when is_reference(ref), do: state
  defp sweep_project(state), do: start_project(state)

  defp start_project(%{task_ref: ref} = state) when is_reference(ref),
    do: %{state | rerun?: true}

  defp start_project(state) do
    # Task.start, not Task.async: the task must not be linked to this
    # singleton, and the monitor is the only completion signal needed — it
    # fires on normal exit and crash alike.
    {:ok, pid} = Task.start(&warm/0)

    %{state | task_ref: Process.monitor(pid)}
  end

  # Built profiles first: they are what a project default may name, and the
  # registry keeps them across a topology reload, so both projections run
  # off the same triggers.
  defp warm do
    _ = ProjectProfiles.warm()
    RoutingPolicy.warm()
  end

  defp schedule_sweep(state) do
    Process.send_after(self(), :sweep, @sweep_interval + :rand.uniform(5_000))
    state
  end
end
