defmodule IxwayWeb.QueueLive do
  @moduledoc "Durable-work board shared by operations, verified custody and project metadata views."
  use IxwayWeb, :live_view
  alias Ixway.Batches.Queue
  alias Ixway.Commands
  alias Ixway.Operator.Settings
  alias IxwayWeb.{AccessPolicy, QueueComponents, ScopeLine}
  alias Plug.Conn.Query

  @actions %{
    "pause_batch" => :pause,
    "resume_batch" => :resume,
    "run_now" => :run_now,
    "cancel_batch" => :cancel
  }

  @impl true
  def mount(_params, _session, socket) do
    {audience, active, title} =
      case socket.view do
        IxwayWeb.Me.JobsLive -> {:mine, :my_jobs, "Jobs"}
        IxwayWeb.ProjectJobsLive -> {:project, :workload, "Jobs"}
        _ -> {:operations, :queue, "Jobs"}
      end

    {:ok,
     assign(socket,
       page_title: title,
       audience: audience,
       active: active,
       snapshot: nil,
       batches_enabled: Settings.value!("routing.batches_enabled"),
       loading: false,
       stale: false,
       frozen: false,
       timer: nil,
       custody_keys: MapSet.new(),
       queue_signal: nil,
       selected: nil,
       group: nil,
       filters: %{},
       shown: %{},
       return_to: path(audience)
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    filters =
      params
      |> Map.take(~w(q batch group))
      |> Map.filter(fn {_, v} -> is_binary(v) end)
      |> Map.merge(IxwayWeb.TableFilters.normalize(params, ~w(lane project)))

    changed = filters != socket.assigns.filters

    scope_changed =
      Map.take(filters, ~w(q lane project)) !=
        Map.take(socket.assigns.filters, ~w(q lane project))

    socket =
      assign(socket,
        filters: filters,
        selected: filters["batch"],
        group: filters["group"],
        return_to: path(socket.assigns.audience) <> query(Map.take(filters, ["batch"]))
      )

    socket =
      if changed,
        do:
          socket
          |> cancel_async(:queue)
          |> assign(
            loading: false,
            snapshot: nil,
            shown: if(scope_changed, do: %{}, else: socket.assigns.shown)
          ),
        else: socket

    {:noreply,
     if(connected?(socket),
       do: socket |> subscribe_mine() |> load() |> maybe_arm(),
       else: socket
     )}
  end

  @impl true
  def handle_info(
        :personal_queue_changed,
        %{assigns: %{audience: :mine, queue_signal: nil}} = socket
      ),
      do:
        {:noreply,
         assign(socket, :queue_signal, Process.send_after(self(), :read_personal_queue, 200))}

  def handle_info(:personal_queue_changed, socket), do: {:noreply, socket}

  def handle_info(:read_personal_queue, %{assigns: %{loading: true}} = socket),
    do:
      {:noreply,
       assign(socket, :queue_signal, Process.send_after(self(), :read_personal_queue, 200))}

  def handle_info(:read_personal_queue, socket),
    do: {:noreply, socket |> assign(:queue_signal, nil) |> load()}

  def handle_info(:refresh_queue, socket),
    do:
      {:noreply,
       if(socket.assigns.frozen, do: socket, else: socket |> subscribe_mine() |> load() |> arm())}

  @impl true
  def handle_async(:queue, {:ok, {:ok, snapshot}}, socket) do
    accept = socket.assigns.loading or not socket.assigns.frozen
    socket = assign(socket, loading: false)

    {:noreply,
     if(accept,
       do: assign(socket, snapshot: snapshot, batches_enabled: snapshot.enabled, stale: false),
       else: socket
     )}
  end

  def handle_async(:queue, {:exit, {:shutdown, :cancel}}, socket),
    do: {:noreply, assign(socket, loading: false)}

  def handle_async(:queue, _failure, socket),
    do: {:noreply, assign(socket, loading: false, stale: true)}

  defp load(%{assigns: %{loading: true}} = socket), do: socket

  defp load(socket) do
    %{current_scope: scope, audience: audience, filters: filters} = socket.assigns

    socket
    |> assign(loading: true)
    |> start_async(:queue, fn -> Queue.browse(scope, audience, filters) end)
  end

  defp subscribe_mine(%{assigns: %{audience: :mine}} = socket),
    do:
      assign(
        socket,
        :custody_keys,
        Queue.subscribe_mine(socket.assigns.current_scope, socket.assigns.custody_keys)
      )

  defp subscribe_mine(socket), do: socket

  defp maybe_arm(%{assigns: %{frozen: true}} = socket), do: socket
  defp maybe_arm(socket), do: arm(socket)

  defp arm(socket) do
    if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)
    assign(socket, timer: Process.send_after(self(), :refresh_queue, 5_000))
  end

  @impl true
  def handle_event(event, params, socket) do
    AccessPolicy.event(socket.view, event, params, socket, fn params, socket ->
      interact(event, params, socket)
    end)
  end

  defp interact("freeze", _params, %{assigns: %{audience: :mine}} = socket),
    do: {:noreply, socket}

  defp interact("freeze", _params, %{assigns: %{frozen: true}} = socket),
    do: {:noreply, socket |> assign(frozen: false) |> load() |> arm()}

  defp interact("freeze", _params, socket) do
    if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)
    {:noreply, socket |> cancel_async(:queue) |> assign(loading: false, frozen: true, timer: nil)}
  end

  defp interact("refresh", _params, socket), do: {:noreply, load(socket)}

  defp interact("more", %{"lane" => lane}, socket),
    do: {:noreply, assign(socket, shown: Map.update(socket.assigns.shown, lane, 24, &(&1 + 12)))}

  defp interact("filter", %{"filter" => filters}, socket) do
    filters =
      Map.merge(
        Map.take(filters, ["q"]),
        IxwayWeb.TableFilters.normalize(filters, ~w(lane project))
      )
      |> Map.reject(fn {_, v} -> v == "" end)

    {:noreply, push_patch(socket, to: path(socket.assigns.audience) <> query(filters))}
  end

  defp interact("lookup", %{"lookup" => %{"id" => id}}, socket) do
    filters = Map.put(socket.assigns.filters, "batch", String.trim(id)) |> Map.delete("group")

    {:noreply,
     socket
     |> push_patch(to: path(socket.assigns.audience) <> query(filters) <> "#queue-submission")}
  end

  defp interact(event, %{"id" => id}, socket) when is_map_key(@actions, event) do
    case Queue.command(socket.assigns.current_scope, id, @actions[event], socket.assigns.audience) do
      :ok ->
        Commands.after_commit(fn -> send(self(), :refresh_queue) end)

        {:noreply,
         socket
         |> cancel_async(:queue)
         |> assign(loading: false, frozen: false)
         |> put_flash(:info, success(@actions[event]))
         |> arm()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, failure(reason))}
    end
  end

  defp success(:pause),
    do: "This submission's pending requests are paused. Running requests continue."

  defp success(:resume), do: "This submission's pending requests are resumed."

  defp success(:run_now),
    do: "Submission holds released. Routing, authorization and capacity still apply."

  defp success(:cancel),
    do: "Cancellation requested for this submission. Dispatched work may still bill."

  defp failure(:forbidden),
    do:
      "This action requires current custody or project/operator authority and recent authentication."

  defp failure(:not_found), do: "This submission is no longer available."

  defp failure(:not_pending),
    do: "This submission has no unexpired pending requests. Refresh the view."

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={@active}
    >
      <div id="inference-queue" class="space-y-5" data-frozen={to_string(@frozen)}>
        <div class="flex flex-wrap items-start justify-between gap-3">
          <.page_heading
            title={@page_title}
            live={@audience == :mine}
            scope={scope_text(@snapshot, @audience, @frozen)}
            ask={%{page: Atom.to_string(@active), window: "live"}}
            current_scope={@current_scope}
          >
            <:info label="About queue order">
              Projected dispatch turns describe claims across virtual keys, before routing and capacity admission.
              Collection releases separate gateway calls together; an engine's batching and completion order are unknown.
              Filtered and custody-scoped views withhold global positions.
            </:info>
          </.page_heading>
          <div class="flex flex-wrap gap-2">
            <.link
              :if={@audience == :mine and Ixway.CloudAgents.available?(@current_scope)}
              navigate={~p"/me/jobs/cloud-agent"}
              class="btn btn-ghost btn-sm"
            >
              Cloud Agent pilot
            </.link>
            <.link :if={@audience == :project} navigate={~p"/workload"} class="btn btn-ghost btn-sm">Workload →</.link>
            <.link
              :if={AccessPolicy.allowed?(IxwayWeb.FleetLive, @current_scope)}
              navigate={~p"/fleet"}
              class={
                if @audience == :mine,
                  do: "link self-center text-sm italic",
                  else: "btn btn-ghost btn-sm"
              }
            >{if @audience == :mine, do: "See gateway capacity in Fleet", else: "Capacity →"}</.link>
            <.link
              :if={AccessPolicy.configure_gateway?(@current_scope)}
              navigate={~p"/configure/routing?tab=advanced"}
              class={
                if @audience == :mine,
                  do: "link self-center text-sm italic",
                  else: "btn btn-ghost btn-sm"
              }
            >{if @audience == :mine, do: "Manage queue settings in Routing", else: "Configure →"}</.link>
            <button
              :if={@audience != :mine}
              id="queue-freeze"
              phx-click="freeze"
              class="btn btn-ghost btn-sm"
            >{if @frozen,
              do: "Resume view",
              else: "Freeze view"}</button>
            <button
              :if={@audience != :mine}
              id="queue-refresh"
              phx-click="refresh"
              class="btn btn-ghost btn-sm"
              disabled={@loading or @frozen}
            >Refresh</button>
          </div>
        </div>
        <Layouts.page_tabs active={@active} current_scope={@current_scope} />
        <div :if={@stale} id="queue-stale" role="status" class="alert alert-warning">
          Refresh failed. {if @snapshot,
            do: "Showing the last successful snapshot.",
            else: "Work state is unavailable."}
        </div>
        <div :if={!@batches_enabled} id="queue-disabled" class="alert alert-warning">
          Batch admission and new claims are paused. Known provider work continues reconciling.
          <.link
            :if={AccessPolicy.configure_gateway?(@current_scope)}
            navigate={~p"/configure/routing?tab=advanced"}
            class="link"
          >Configure →</.link>
        </div>
        <div :if={@snapshot && @snapshot.clipped} id="queue-clipped" class="alert alert-warning">
          Showing 2,000 matching active requests. Counts are partial; refine the filters or open a submission by ID.
        </div>
        <.form
          for={to_form(@filters, as: :filter)}
          id="queue-filters"
          phx-change="filter"
          phx-submit="filter"
          class="grid items-end gap-3 sm:grid-cols-2 lg:grid-cols-3"
        >
          <.input
            type="search"
            name="filter[q]"
            value={@filters["q"] || ""}
            label="Find job, request, key or model"
            phx-debounce="400"
          />
          <.input
            type="select"
            multiple
            name="filter[lane][]"
            value={@filters["lane"] || ""}
            label="State"
            options={
              [{"All active states", ""}] ++
                Enum.map(QueueComponents.lanes(), fn {k, v} -> {v, Atom.to_string(k)} end)
            }
          />
          <.input
            :if={@audience == :project}
            type="select"
            multiple
            name="filter[project][]"
            value={@filters["project"] || ""}
            label="Project"
            options={
              [{"All authorized projects", ""}] ++
                Enum.map((@snapshot && @snapshot.projects) || [], &{&1.name, &1.id})
            }
          />
        </.form>
        <details class="rounded-box border border-base-300 p-3">
          <summary class="cursor-pointer text-sm">Open submission by ID</summary>
          <.form
            for={to_form(%{}, as: :lookup)}
            id="queue-lookup"
            phx-submit="lookup"
            class="mt-3 flex flex-wrap items-end gap-3"
          >
            <.input type="text" name="lookup[id]" value="" label="Submission ID" required />
            <button class="btn btn-sm">Open submission</button>
          </.form>
        </details>
        <div
          :if={!@snapshot && !@stale}
          id="queue-loading"
          class="rounded-box border border-base-300 bg-base-100 px-5 py-10 text-center text-sm text-muted"
          role="status"
        >
          Loading work…
        </div>
        <div :if={@snapshot} class="space-y-4">
          <div
            id="queue-triage"
            class="flex flex-wrap gap-3 text-sm"
            aria-label="Backlog summary"
          >
            <span><strong>{@snapshot.attention}</strong> need attention</span>
            <span><strong>{@snapshot.expiring}</strong> expire within 5m</span>
            <span>Oldest pending: {QueueComponents.age(@snapshot.oldest, @snapshot.at)}</span>
            <span :if={@snapshot.clipped} class="text-warning">Matching snapshot · partial</span>
          </div>
          <QueueComponents.inspector
            :if={@selected || @group}
            snapshot={@snapshot}
            filters={@filters}
            via={@active}
            audience={@audience}
            scope={@current_scope}
            return_to={@return_to}
            stale={@stale or @frozen}
          />
          <.empty_state
            :if={@snapshot.item_count == 0}
            reason={:none}
            title="No matching active work"
          >
            <.link
              href={Ixway.Docs.url("routing-policy#dispatch-and-batches")}
              target="_blank"
              class="link"
            >Submit through the batch API.</.link>
          </.empty_state>
          <QueueComponents.board
            :if={@snapshot.item_count > 0}
            snapshot={@snapshot}
            filters={@filters}
            shown={@shown}
            via={@active}
            selected={@selected}
            group={@group}
          />
          <QueueComponents.recent snapshot={@snapshot} filters={@filters} via={@active} />
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp scope_text(snapshot, mode, frozen) do
    audience =
      %{operations: "gateway", mine: "mine", project: "project"}[mode]

    extra = [audience]
    state = if frozen, do: "frozen", else: "live"

    case snapshot do
      nil ->
        ScopeLine.live(nil, nil, extra: extra, state: state)

      %{item_count: count, filtered: filtered, at: at} ->
        ScopeLine.live({count, "active request"}, at,
          extra: extra,
          state: state,
          filtered: filtered
        )
    end
  end

  @doc false
  def path(:mine), do: "/me/jobs"
  def path(:project), do: "/workload/jobs"
  def path(_), do: "/gateway/queue"

  defp query(params),
    do: if(map_size(params) == 0, do: "", else: "?" <> Query.encode(params))
end
