defmodule IxwayWeb.DashboardLive.Index do
  @moduledoc """
  `/dashboards` — the viewer's own dashboards and the shared ones they can run
  in full (`Ixway.Dashboards.list/1`; a shared dashboard with a widget the
  viewer's scope cannot run is not listed). Create, rename and delete are
  the owner's, and each goes through the context, which checks ownership
  again.
  """

  use IxwayWeb, :live_view

  alias Ixway.Dashboards
  alias IxwayWeb.{ScopeLine, TimeText}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Dashboards")
     |> assign(:renaming, nil)
     |> load()}
  end

  defp load(socket) do
    socket
    |> assign(:dashboards, Dashboards.list(socket.assigns.current_scope))
    |> assign(:read_at, DateTime.utc_now())
    |> put_rows()
  end

  # The table's rows carry what a cell reads (the grid keeps its slots, so a
  # cell cannot read page assigns): ownership and whether the row is renaming.
  defp put_rows(%{assigns: %{dashboards: dashboards, renaming: renaming}} = socket) do
    user_id = socket.assigns.current_scope.user.id

    rows =
      Enum.map(dashboards, fn d ->
        %{
          id: d.id,
          name: d.name,
          visibility: d.visibility,
          mine?: d.owner_id == user_id,
          widgets: length(d.widgets),
          updated_at: d.updated_at,
          renaming?: renaming == d.id
        }
      end)

    assign(socket, :rows, rows)
  end

  defp row_href(%{renaming?: true}), do: nil
  defp row_href(%{id: id}), do: ~p"/dashboards/#{id}"

  @impl true
  def handle_event("create", %{"name" => name}, socket) do
    case Dashboards.create(socket.assigns.current_scope, %{"name" => String.trim(name)}) do
      {:ok, dashboard} -> {:noreply, push_navigate(socket, to: ~p"/dashboards/#{dashboard.id}")}
      {:error, _reason} -> {:noreply, put_flash(socket, :error, name_error())}
    end
  end

  def handle_event("start_rename", %{"id" => id}, socket),
    do: {:noreply, socket |> assign(:renaming, id) |> put_rows()}

  def handle_event("cancel_rename", _params, socket),
    do: {:noreply, socket |> assign(:renaming, nil) |> put_rows()}

  def handle_event("rename", %{"dashboard_id" => id, "name" => name}, socket) do
    case Dashboards.update(socket.assigns.current_scope, id, %{"name" => String.trim(name)}) do
      {:ok, _dashboard} ->
        {:noreply, socket |> assign(:renaming, nil) |> load()}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, put_flash(socket, :error, name_error())}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Only the owner can change this dashboard.")}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    case Dashboards.delete(socket.assigns.current_scope, id) do
      :ok ->
        {:noreply, load(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Only the owner can delete this dashboard.")}
    end
  end

  defp name_error, do: "A name of 1–120 characters, not already used, is needed."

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
          title="Dashboards"
          scope={ScopeLine.read(nil, {length(@dashboards), "dashboard"}, @read_at)}
          ask={%{page: "Dashboards"}}
          current_scope={@current_scope}
        >
          <:info label="About dashboards">
            A dashboard is a saved set of Data Explorer questions. Each widget runs under the permissions of whoever is looking.
          </:info>
          <:aside>
            <.link navigate={~p"/explore"} class="link link-hover text-xs text-base-content/60">
              Data Explorer
            </.link>
          </:aside>
        </.page_heading>

        <form id="dashboard-create" phx-submit="create" class="flex max-w-md gap-2">
          <input
            id="dashboard-create-name"
            name="name"
            placeholder="New dashboard name"
            maxlength="120"
            required
            aria-label="New dashboard name"
            class="input input-sm input-bordered min-w-0 flex-1"
          />
          <button type="submit" class="btn btn-sm btn-primary">Create</button>
        </form>

        <p :if={@dashboards == []} id="dashboards-empty" class="text-sm text-base-content/60">
          No dashboards yet. Run a question in
          <.link navigate={~p"/explore"} class="link">Data Explorer</.link> and add it to one.
        </p>

        <.live_component
          :if={@rows != []}
          module={IxwayWeb.DataTable}
          id="dashboards-table"
          rows={@rows}
          row_id={& &1.id}
          row_drill={&row_href/1}
          sort={{:name, :asc}}
          label="Dashboards"
        >
          <:col :let={d} label="Name" sort={:name}>
            <span id={"dashboard-#{d.id}"}>
              <%= if d.renaming? do %>
                <form id={"dashboard-#{d.id}-rename"} phx-submit="rename" class="flex flex-1 gap-1">
                  <input type="hidden" name="dashboard_id" value={d.id} />
                  <input
                    name="name"
                    value={d.name}
                    maxlength="120"
                    aria-label="Dashboard name"
                    class="input input-sm input-bordered min-w-0 flex-1"
                  />
                  <button type="submit" class="btn btn-sm">Save</button>
                  <button type="button" phx-click="cancel_rename" class="btn btn-sm btn-ghost">
                    Cancel
                  </button>
                </form>
              <% else %>
                {d.name}
              <% end %>
            </span>
          </:col>
          <:col :let={d} label="Visibility" sort={:visibility}>
            <.chip value={d.visibility} title="Visibility" />
          </:col>
          <:col :let={d} label="Owner" sort={:mine?}>
            {if d.mine?, do: "mine", else: "from a colleague"}
          </:col>
          <:col :let={d} label="Widgets" sort={:widgets} align="right" class="is-num">
            {delimit(d.widgets)}
          </:col>
          <:col :let={d} label="Updated" sort={:updated_at} class="tabular-nums">
            {TimeText.display(d.updated_at, :short)}
          </:col>
          <:col :let={d} label="Actions" align="right">
            <span :if={d.mine? and not d.renaming?} class="inline-flex gap-1">
              <button
                id={"dashboard-#{d.id}-rename-button"}
                type="button"
                phx-click="start_rename"
                phx-value-id={d.id}
                class="btn btn-xs btn-ghost"
              >
                Rename
              </button>
              <button
                id={"dashboard-#{d.id}-delete"}
                type="button"
                phx-click="delete"
                phx-value-id={d.id}
                data-confirm={"Delete #{d.name}?"}
                class="btn btn-xs btn-ghost"
              >
                Delete
              </button>
            </span>
          </:col>
        </.live_component>
      </div>
    </Layouts.app>
    """
  end
end
