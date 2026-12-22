defmodule IxwayWeb.DashboardLive.Show do
  @moduledoc """
  `/dashboards/:id` — one user-built dashboard (`Ixway.Dashboards`).

  A grid of widgets on three columns. Each widget runs through
  `Ixway.Dashboards.run_widget/2` in its own `start_async`, under the
  *viewer's* scope, so a skeleton stands in for each until its figures land
  and one slow or refused widget holds up no other. A refused widget shows
  its Problem and no data.

  The owner can edit: rename the dashboard, set it personal or shared,
  reorder, resize, retitle and remove widgets. Every edit goes through the
  `Ixway.Dashboards` context, which checks ownership again; this page never
  writes the stored widgets itself, and a non-owner who sends an edit event
  anyway gets a refusal and no change. A dashboard the viewer cannot see
  (missing, personal to someone else, or shared with a widget their scope
  cannot run) reads as missing.
  """

  use IxwayWeb, :live_view

  alias Ixway.Dashboards
  alias Ixway.Query.Problem
  alias IxwayWeb.DashboardLive.Widget

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case Dashboards.get(socket.assigns.current_scope, id) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "That dashboard is not available to you.")
         |> push_navigate(to: ~p"/dashboards")}

      dashboard ->
        {:ok,
         socket
         |> assign(:page_title, dashboard.name)
         |> assign(:editing, false)
         |> assign(:queue, [])
         |> assign_dashboard(dashboard)
         |> run_widgets(dashboard.widgets)}
    end
  end

  defp assign_dashboard(socket, dashboard) do
    owner? = dashboard.owner_id == socket.assigns.current_scope.user.id

    socket
    |> assign(:dashboard, dashboard)
    |> assign(:owner?, owner?)
    |> assign(:editing, socket.assigns.editing and owner?)
    |> assign(
      :states,
      Map.take(socket.assigns[:states] || %{}, Enum.map(dashboard.widgets, & &1["id"]))
    )
  end

  # One task per widget, but one at a time: the query executor admits a
  # single in-flight query per principal and answers a second with `:busy`,
  # so a dashboard's widgets queue behind each other rather than refuse each
  # other. Connected only, so the static render is skeletons.
  defp run_widgets(socket, widgets) do
    if connected?(socket) do
      socket
      |> update(:states, fn states ->
        Enum.reduce(widgets, states, &Map.put(&2, &1["id"], :loading))
      end)
      |> assign(:queue, widgets)
      |> start_next()
    else
      assign(socket, :queue, [])
    end
  end

  defp start_next(%{assigns: %{queue: [widget | rest]}} = socket) do
    scope = socket.assigns.current_scope
    id = widget["id"]
    socket = assign(socket, :queue, rest)

    if Map.has_key?(socket.assigns.states, id) do
      start_async(socket, {:widget, id}, fn ->
        {Dashboards.run_widget(scope, widget), DateTime.utc_now()}
      end)
    else
      start_next(socket)
    end
  end

  defp start_next(socket), do: socket

  @impl true
  def handle_async({:widget, id}, {:ok, {{:ok, result, viz}, at}}, socket),
    do: {:noreply, socket |> put_state(id, {:ok, result, viz, at}) |> start_next()}

  def handle_async({:widget, id}, {:ok, {{:error, problem}, _at}}, socket),
    do: {:noreply, socket |> put_state(id, {:error, problem}) |> start_next()}

  def handle_async({:widget, id}, {:exit, _reason}, socket) do
    problem = Problem.new("widget", "The widget could not be run.")
    {:noreply, socket |> put_state(id, {:error, problem}) |> start_next()}
  end

  # A widget removed while its task was in flight has no tile to fill.
  defp put_state(socket, id, state) do
    if Map.has_key?(socket.assigns.states, id),
      do: update(socket, :states, &Map.put(&1, id, state)),
      else: socket
  end

  @impl true
  def handle_event("toggle_edit", _params, socket),
    do: {:noreply, assign(socket, :editing, socket.assigns.owner? and not socket.assigns.editing)}

  def handle_event("rename", %{"name" => name}, socket),
    do: edit(socket, &Dashboards.update(&1, socket.assigns.dashboard.id, %{"name" => name}))

  def handle_event("visibility", %{"visibility" => visibility}, socket),
    do:
      edit(
        socket,
        &Dashboards.update(&1, socket.assigns.dashboard.id, %{"visibility" => visibility})
      )

  def handle_event("move", %{"id" => id, "dir" => dir}, socket) do
    ids = Enum.map(socket.assigns.dashboard.widgets, & &1["id"])

    case Enum.find_index(ids, &(&1 == id)) do
      nil ->
        edit(socket, fn _scope -> {:error, :not_found} end)

      at ->
        edit(socket, &Dashboards.move_widget(&1, socket.assigns.dashboard.id, id, at + step(dir)))
    end
  end

  def handle_event("width", %{"id" => id, "width" => width}, socket) do
    case Integer.parse(width) do
      {width, ""} -> replace_widget(socket, id, &Map.put(&1, "width", width))
      _ -> edit(socket, fn _scope -> {:error, :not_found} end)
    end
  end

  def handle_event("retitle", %{"widget_id" => id, "title" => title}, socket),
    do: replace_widget(socket, id, &Map.put(&1, "title", title))

  def handle_event("remove", %{"id" => id}, socket),
    do: edit(socket, &Dashboards.remove_widget(&1, socket.assigns.dashboard.id, id))

  defp step("up"), do: -1
  defp step(_down), do: 1

  defp replace_widget(socket, id, fun) do
    widgets =
      Enum.map(socket.assigns.dashboard.widgets, fn widget ->
        if widget["id"] == id, do: fun.(widget), else: widget
      end)

    edit(socket, &Dashboards.update(&1, socket.assigns.dashboard.id, %{"widgets" => widgets}))
  end

  # The context is the guard: it rejects anyone but the owner.
  defp edit(socket, write) do
    case write.(socket.assigns.current_scope) do
      {:ok, dashboard} ->
        {:noreply,
         socket
         |> assign(:page_title, dashboard.name)
         |> assign_dashboard(dashboard)}

      {:error, %Ecto.Changeset{}} ->
        {:noreply,
         put_flash(socket, :error, "A name of 1–120 characters, not already used, is needed.")}

      {:error, {:invalid, [problem | _]}} ->
        {:noreply, put_flash(socket, :error, problem.message)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Only the owner can change this dashboard.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:dashboards}
    >
      <div class="flex flex-col gap-4">
        <.page_heading
          title={@dashboard.name}
          scope={"#{length(@dashboard.widgets)} widgets · #{@dashboard.visibility}"}
          ask={%{page: "Dashboard", dashboard: @dashboard.id}}
          current_scope={@current_scope}
        >
          <:info label="About this dashboard">
            Each widget is a query run under your own permissions, so a figure here is what you may read, not what the author could.
          </:info>
          <:aside>
            <.link navigate={~p"/dashboards"} class="link link-hover text-xs text-base-content/60">
              All dashboards
            </.link>
            <button
              :if={@owner?}
              id="dashboard-edit"
              type="button"
              phx-click="toggle_edit"
              aria-pressed={to_string(@editing)}
              class={["btn btn-xs", @editing && "btn-active"]}
            >
              {if @editing, do: "Done", else: "Edit"}
            </button>
          </:aside>
        </.page_heading>

        <div :if={@editing} id="dashboard-settings" class="flex flex-wrap items-end gap-4">
          <form id="dashboard-rename" phx-submit="rename" class="flex gap-1">
            <input
              id="dashboard-rename-input"
              name="name"
              value={@dashboard.name}
              maxlength="120"
              aria-label="Dashboard name"
              class="input input-sm input-bordered"
            />
            <button type="submit" class="btn btn-sm">Rename</button>
          </form>
          <form id="dashboard-visibility" phx-change="visibility" class="flex items-center gap-2">
            <label for="dashboard-visibility-select" class="text-xs">Visibility</label>
            <IxwayWeb.CoreComponents.native_picker
              id="dashboard-visibility-select"
              name="visibility"
              class="select select-sm select-bordered"
            >
              <option value="personal" selected={@dashboard.visibility == :personal}>Personal</option>
              <option value="shared" selected={@dashboard.visibility == :shared}>Shared</option>
            </IxwayWeb.CoreComponents.native_picker>
            <.info label="About sharing">
              A shared dashboard is shown only to people whose own permissions can run every widget on it.
            </.info>
          </form>
        </div>

        <p :if={@dashboard.widgets == []} id="dashboard-empty" class="text-sm text-base-content/60">
          No widgets yet. Run a question in
          <.link navigate={~p"/explore"} class="link">Data Explorer</.link> and add it here.
        </p>

        <div id="dashboard-grid" class="grid grid-cols-1 gap-4 md:grid-cols-3">
          <Widget.card
            :for={{widget, i} <- Enum.with_index(@dashboard.widgets)}
            widget={widget}
            state={Map.get(@states, widget["id"], :loading)}
            editing={@editing}
            first={i == 0}
            last={i == length(@dashboard.widgets) - 1}
          />
        </div>
      </div>
    </Layouts.app>
    """
  end
end
