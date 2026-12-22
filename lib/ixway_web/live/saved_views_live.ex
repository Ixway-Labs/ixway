defmodule IxwayWeb.SavedViewsLive do
  @moduledoc """
  `/views`: every saved view the reader has (ADR-0217), with rename and
  delete.

  Off-nav, like Explore: it belongs to no space, and a view opened from it
  opens its page in that page's own space. Any signed-in account may open it
  (`IxwayWeb.AccessPolicy`), because it lists only the reader's own views
  (`Ixway.SavedViews.list/1`). A row opens its view by linking to the
  view's address; the page it lands on admits the reader as it would for any
  URL, so a view of a page the reader may no longer open is refused there.

  Its `saved_view:*` events are its own: `IxwayWeb.SavedViews.Hook` handles
  them only on a page that can be saved. Each write goes through
  `Ixway.SavedViews`, which admits only the author, and refreshes the
  header's list.
  """
  use IxwayWeb, :live_view

  alias Ixway.SavedViews, as: Store
  alias IxwayWeb.{SavedViewComponents, SavedViews, ScopeLine, TimeText}
  alias IxwayWeb.SavedViews.Hook

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Saved views")
     |> assign(dialog: nil, error: nil)
     |> load()}
  end

  @impl true
  def handle_event("saved_view:rename_open", %{"id" => id}, socket) do
    case Store.get(socket.assigns.current_scope, id) do
      nil -> {:noreply, missing(socket)}
      view -> {:noreply, assign(socket, dialog: {:rename, view}, error: nil)}
    end
  end

  def handle_event("saved_view:close", _params, socket),
    do: {:noreply, assign(socket, dialog: nil, error: nil)}

  def handle_event("saved_view:rename", %{"view_id" => id, "name" => name}, socket) do
    case Store.update(socket.assigns.current_scope, id, %{name: name}) do
      {:ok, _view} -> {:noreply, socket |> assign(dialog: nil, error: nil) |> load()}
      {:error, :not_found} -> {:noreply, missing(socket)}
      {:error, reason} -> {:noreply, assign(socket, :error, Hook.message(reason))}
    end
  end

  def handle_event("saved_view:delete", %{"id" => id}, socket) do
    case Store.delete(socket.assigns.current_scope, id) do
      :ok -> {:noreply, socket |> load() |> put_flash(:info, "Deleted the view.")}
      {:error, _reason} -> {:noreply, missing(socket)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp missing(socket) do
    socket
    |> assign(dialog: nil, error: nil)
    |> load()
    |> put_flash(:error, "That view no longer exists.")
  end

  # The rows, and the header's list from the same read.
  defp load(socket) do
    scope = socket.assigns.current_scope
    views = Store.list(scope)
    pages = SavedViews.pages()

    rows =
      Enum.map(views, fn view ->
        page = SavedViews.page_of(view, pages)

        view
        |> SavedViews.item(pages)
        |> Map.put(:space, page && space_label(page.space))
      end)

    assign(socket,
      rows: rows,
      dashboard_shell: %{socket.assigns.dashboard_shell | views: SavedViews.header(views)}
    )
  end

  defp space_label(space) do
    Enum.find_value(Layouts.nav_spaces(), fn s -> if s.id == space, do: s.label end)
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
      active={:views}
    >
      <.page_heading
        title="Saved views"
        scope={ScopeLine.read(nil, {length(@rows), "view"}, nil, extra: ["only you"])}
      >
        <:info label="About saved views">
          A saved view keeps a page's filters and window. Opening one opens the page with your own
          access, as any link would.
        </:info>
      </.page_heading>

      <div :if={@rows == []} id="saved-views-none">
        <.empty_state reason={:none_yet} title="No saved views yet">
          Filter a page, then choose <b>Saved views › Save this view…</b> beside its title.
        </.empty_state>
      </div>

      <.panel :if={@rows != []} id="saved-views-panel" title="Your views">
        <.live_component
          module={IxwayWeb.DataTable}
          id="saved-views-table"
          rows={@rows}
          row_id={& &1.id}
          row_drill={& &1.href}
          sort={{:name, :asc}}
        >
          <:col :let={row} label="Name" sort={:name}>{row.name}</:col>
          <:col :let={row} label="Page" sort={:page_label}>
            {row.page_label}<span :if={row.space} class="text-base-content/60"> · {row.space}</span>
          </:col>
          <:col :let={row} label="Window" sort={:window}>{row.window}</:col>
          <:col :let={row} label="Updated" sort={:updated_at} class="tabular-nums">
            {TimeText.display(row.updated_at, :short)}
          </:col>
          <:col :let={row} label="Actions" align="right">
            <span class="inline-flex gap-1">
              <button
                id={"saved-views-rename-#{row.id}"}
                type="button"
                class="btn btn-ghost btn-xs"
                phx-click="saved_view:rename_open"
                phx-value-id={row.id}
              >
                Rename
              </button>
              <button
                id={"saved-views-delete-#{row.id}"}
                type="button"
                class="btn btn-ghost btn-xs"
                phx-click="saved_view:delete"
                phx-value-id={row.id}
                data-confirm={"Delete the view “#{row.name}”?"}
              >
                Delete
              </button>
            </span>
          </:col>
        </.live_component>
      </.panel>

      <SavedViewComponents.rename_dialog
        :if={match?({:rename, _}, @dialog)}
        view={elem(@dialog, 1)}
        error={@error}
      />
    </Layouts.app>
    """
  end
end
