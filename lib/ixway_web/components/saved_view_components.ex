defmodule IxwayWeb.SavedViewComponents do
  @moduledoc """
  The saved views controls (ADR-0217; the *SavedViews* card): the header's
  *Saved views* menu, the per-page control in `page_heading`, and the save
  and rename dialogs.

  Every control is a `<details>` menu or a native dialog. The events they
  send are `saved_view:*`, which `IxwayWeb.SavedViews.Hook` handles on a
  saveable page and `IxwayWeb.SavedViewsLive` on `/views`; opening a view is
  always a plain link to its address.
  """
  use Phoenix.Component
  use IxwayWeb, :verified_routes

  import IxwayWeb.CoreComponents, only: [icon: 1, input: 1]
  import IxwayWeb.DashboardComponents, only: [editor_surface: 1]

  alias IxwayWeb.SavedViews
  alias Phoenix.LiveView.JS

  @doc """
  The header's *Saved views* menu: the reader's views across pages, each a
  link to its address with its page and window, and a link to `/views`.
  `header` is `IxwayWeb.SavedViews.header/1`.
  """
  attr :header, :map, required: true
  attr :current, :boolean, default: false, doc: "whether the reader is on `/views`"

  @spec header_menu(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def header_menu(assigns) do
    ~H"""
    <details
      id="saved-views-menu"
      class="dropdown dropdown-end"
      phx-click-away={JS.dispatch("ixway:close-menu")}
      phx-window-keydown={JS.dispatch("ixway:close-menu")}
      phx-key="Escape"
    >
      <summary
        id="saved-views-open"
        data-header-tip="Saved views"
        class="ix-header-link btn btn-ghost btn-sm max-xl:btn-square gap-1.5 list-none"
        aria-current={@current && "page"}
        aria-label="Saved views"
      >
        <.icon name="hero-bookmark" class="size-5" />
        <span class="hidden xl:inline">Saved views</span>
      </summary>
      <ul class="menu dropdown-content z-40 mt-2 w-80 max-w-[calc(100vw-2rem)] rounded-box border border-base-300 bg-base-100 p-2">
        <li
          :if={@header.items == []}
          id="saved-views-empty"
          class="px-2 py-1 text-xs text-base-content/60"
        >
          No saved views yet. Save one from a page's heading.
        </li>
        <li :for={item <- @header.items} id={"saved-views-item-#{item.id}"}>
          <.view_link item={item} />
        </li>
        <li class="mt-1 border-t border-base-300 pt-1">
          <.link id="saved-views-all" navigate={~p"/views"}>
            {if @header.total > 0, do: "All #{@header.total} saved views", else: "All saved views"}
            <span aria-hidden="true">→</span>
          </.link>
        </li>
        <li :if={IxwayWeb.Dashboards.exposed?()}>
          <.link id="dashboards-open" navigate={~p"/dashboards"}>Dashboards</.link>
        </li>
      </ul>
    </details>
    """
  end

  # One view in a menu: its name, then where it opens and its window. In a
  # page's own menu the page goes without saying (`place` false), and the
  # view the page is on says so in words.
  attr :item, :map, required: true
  attr :current, :boolean, default: false
  attr :place, :boolean, default: true

  defp view_link(%{item: %{href: nil}} = assigns) do
    ~H"""
    <span class="flex flex-col items-start gap-0">
      <span class="w-full truncate">{@item.name}</span>
      <span class="text-xs text-base-content/60">Page removed</span>
    </span>
    """
  end

  defp view_link(assigns) do
    ~H"""
    <.link
      navigate={@item.href}
      aria-current={@current && "page"}
      class="flex flex-col items-start gap-0"
    >
      <span class={["w-full truncate", @current && "font-semibold"]}>{@item.name}</span>
      <%!-- Opacity, not a colour: a current item is drawn inverted by the menu. --%>
      <span class="text-xs opacity-70">{detail(@item, @place, @current)}</span>
    </.link>
    """
  end

  defp detail(item, place?, current?) do
    [place? && item.place, item.window, current? && "current"]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  @doc """
  The per-page control `page_heading` draws beside the title: *Saved views*
  when the page is on none of the reader's views, the view's name when it
  is, and "· modified" once the URL differs from it. `views` is the
  `@saved_views` assign of `IxwayWeb.SavedViews.Hook`.
  """
  attr :views, :map, required: true

  @spec heading_control(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def heading_control(assigns) do
    assigns =
      assign(assigns,
        active: assigns.views.active,
        modified?: assigns.views.modified?,
        pages: SavedViews.pages()
      )

    ~H"""
    <details
      id="saved-view-control"
      class="dropdown"
      phx-click-away={JS.dispatch("ixway:close-menu")}
      phx-window-keydown={JS.dispatch("ixway:close-menu")}
      phx-key="Escape"
    >
      <summary
        id="saved-view-toggle"
        class="btn btn-ghost btn-xs max-w-72 gap-1 list-none"
        aria-label={label(@active, @modified?)}
      >
        <.icon name={if @active, do: "hero-bookmark-solid", else: "hero-bookmark"} class="size-4" />
        <span :if={!@active}>Saved views</span>
        <span :if={@active} id="saved-view-current" class="truncate">{@active.name}</span>
        <span
          :if={@modified?}
          id="saved-view-modified"
          class="shrink-0 font-normal text-base-content/60"
        >
          · modified
        </span>
      </summary>
      <ul
        id="saved-view-menu"
        class="menu dropdown-content z-30 mt-1 w-72 max-w-[calc(100vw-2rem)] rounded-box border border-base-300 bg-base-100 p-2"
      >
        <%= if @active do %>
          <li :if={@modified?}>
            <button
              id="saved-view-update"
              type="button"
              phx-click={push("saved_view:update", @active)}
            >
              Update “{@active.name}”
            </button>
          </li>
          <li>
            <button id="saved-view-save-as" type="button" phx-click={push("saved_view:new")}>
              Save as new view…
            </button>
          </li>
          <li :if={@modified?}>
            <button
              id="saved-view-revert"
              type="button"
              phx-click={push("saved_view:revert", @active)}
            >
              Revert to saved
            </button>
          </li>
          <li class="mt-1 border-t border-base-300 pt-1">
            <button
              id="saved-view-rename"
              type="button"
              phx-click={push("saved_view:rename_open", @active)}
            >
              Rename…
            </button>
          </li>
          <li>
            <button
              id="saved-view-delete"
              type="button"
              phx-click={push("saved_view:delete", @active)}
              data-confirm={"Delete the view “#{@active.name}”?"}
            >
              Delete
            </button>
          </li>
        <% else %>
          <li>
            <button id="saved-view-new" type="button" phx-click={push("saved_view:new")}>
              Save this view…
            </button>
          </li>
        <% end %>
        <li :if={@views.views != []} class="menu-title mt-1 border-t border-base-300 pt-2">Yours</li>
        <li :for={view <- @views.views} id={"saved-view-item-#{view.id}"}>
          <.view_link
            item={SavedViews.item(view, @pages)}
            current={!!@active and @active.id == view.id}
            place={false}
          />
        </li>
        <li class="mt-1 border-t border-base-300 pt-1">
          <.link id="saved-view-all" navigate={~p"/views"}>
            All saved views <span aria-hidden="true">→</span>
          </.link>
        </li>
      </ul>
    </details>
    <.save_dialog :if={@views.dialog == :save} views={@views} />
    <.rename_dialog
      :if={match?({:rename, _}, @views.dialog)}
      view={elem(@views.dialog, 1)}
      error={@views.error}
    />
    """
  end

  defp label(nil, _modified?), do: "Saved views"
  defp label(active, true), do: "Saved view: #{active.name}, modified"
  defp label(active, false), do: "Saved view: #{active.name}"

  # Closes the menu the button sits in, then sends the event.
  defp push(event, view \\ nil) do
    JS.dispatch("ixway:close-menu", to: "#saved-view-control")
    |> JS.push(event, value: if(view, do: %{id: view.id}, else: %{}))
  end

  attr :views, :map, required: true

  # Says exactly what a save keeps: the page, the window and how it behaves,
  # the filters as chips, that the page's defaults still apply, and every
  # param the page ignored, as not saved.
  defp save_dialog(assigns) do
    page = assigns.views.page
    filter = SavedViews.filter(page, assigns.views.current)

    assigns =
      assign(assigns,
        page: page,
        window: SavedViews.window_description(filter),
        chips: SavedViews.chips(page, assigns.views.current, Map.get(assigns.views, :scope)),
        defaults?: SavedViews.defaults_in_force?(page, assigns.views.current)
      )

    ~H"""
    <.editor_surface
      id="saved-view-dialog"
      title="Save view"
      subtitle={"A view of #{@page.label}, visible only to you."}
      cancel={JS.push("saved_view:close")}
      error={@views.error}
      narrow
    >
      <.form for={%{}} id="saved-view-form" phx-submit="saved_view:save">
        <.input
          id="saved-view-name"
          name="name"
          label="Name"
          value=""
          maxlength="120"
          autocomplete="off"
          required
        />
        <dl id="saved-view-saves" class="mt-3 grid grid-cols-[7rem_1fr] gap-x-3 gap-y-2 text-sm">
          <dt class="text-base-content/60">Page</dt>
          <dd>{@page.label}</dd>
          <dt class="text-base-content/60">Window</dt>
          <dd id="saved-view-window">{@window}</dd>
          <dt class="text-base-content/60">Filters</dt>
          <dd id="saved-view-chips" class="flex flex-wrap gap-1">
            <span :if={@chips == []} class="text-base-content/60">—</span>
            <span :for={chip <- @chips} class="badge badge-ghost badge-sm">{chip}</span>
          </dd>
          <dt :if={@defaults?} class="text-base-content/60">Defaults</dt>
          <dd :if={@defaults?} id="saved-view-defaults" class="text-base-content/70">
            The page's own defaults apply when the view opens.
          </dd>
          <dt :if={@views.ignored != []} class="text-base-content/60">Not saved</dt>
          <dd :if={@views.ignored != []} id="saved-view-ignored" class="flex flex-wrap gap-1">
            <span :for={ignored <- @views.ignored} class="badge badge-ghost badge-sm">
              {ignored.param}={raw_text(ignored.raw)} · not saved
            </span>
          </dd>
          <dt class="text-base-content/60">Visible to</dt>
          <dd>Only me</dd>
        </dl>
        <div class="mt-5 flex justify-end">
          <button id="saved-view-submit" type="submit" class="btn btn-primary btn-sm">
            Save view
          </button>
        </div>
      </.form>
    </.editor_surface>
    """
  end

  defp raw_text(raw) when is_binary(raw), do: raw
  defp raw_text(raw) when is_list(raw), do: Enum.join(raw, ",")

  defp raw_text(%{} = raw),
    do: raw |> Map.values() |> Enum.reject(&is_nil/1) |> Enum.join("/")

  defp raw_text(raw), do: inspect(raw)

  @doc "Renames one of the reader's views: `saved_view:rename` with its `view_id` and the new name."
  attr :view, :map, required: true
  attr :error, :string, default: nil

  @spec rename_dialog(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def rename_dialog(assigns) do
    ~H"""
    <.editor_surface
      id="saved-view-rename-dialog"
      title="Rename view"
      subtitle={@view.name}
      cancel={JS.push("saved_view:close")}
      error={@error}
      narrow
    >
      <.form for={%{}} id="saved-view-rename-form" phx-submit="saved_view:rename">
        <input type="hidden" name="view_id" value={@view.id} />
        <.input
          id="saved-view-rename-name"
          name="name"
          label="Name"
          value={@view.name}
          maxlength="120"
          autocomplete="off"
          required
        />
        <div class="mt-5 flex justify-end">
          <button id="saved-view-rename-submit" type="submit" class="btn btn-primary btn-sm">
            Rename
          </button>
        </div>
      </.form>
    </.editor_surface>
    """
  end
end
