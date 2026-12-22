defmodule IxwayWeb.AskDrawerLive do
  @moduledoc """
  Ask in a right-hand drawer on every signed-in dashboard page (ADR-0141 §5.2).

  ## Where it lives

  A sticky nested LiveView, rendered once by the dashboard live session's
  layout (`IxwayWeb.Layouts.dashboard/1`, named in the router), so no page
  threads a socket through `<Layouts.app jumon={assigns[:jumon]} tayori={assigns[:tayori]}>` and the drawer — with a question
  running in it — survives live navigation between pages. Only that live
  session renders it, and only for its signed-in user: the layout passes
  the user's id in the signed session, and a login page, which is in another
  live session, never mounts it. It mounts with no layout of its own and
  reads nothing until it is first opened.

  ## What it knows about the page

  The Search / Ask palette dispatches
  `ixway:ask-open` to this element; the colocated `.AskDrawer` hook answers
  with `open`, the current path and query, and the heading’s bounded display
  context when present. It sends an updated `location` on every `phx:navigate` while the panel is open — a live
  navigation, a filter's `push_patch`, back and forward — so the context
  follows the page. Everything the model is told is derived from that on
  the server by `IxwayWeb.AskContext`, inside `IxwayWeb.AskPanel` — the
  same component `/ask` renders, here with the `ask-drawer` id prefix.

  ## Who it opens for

  An org-wide reader (`IxwayWeb.AccessPolicy.full_dashboard?/1`) gets Ask
  with every tool, on every page. A reader whose dashboard is Configure
  alone — finance, a security administrator — gets it on the Configure areas
  they may open and nowhere else, with the guide and the settings
  tools only (`toolset: :configure`): an `open` from any other address is
  refused, and moving to one closes the panel. What `get_settings` returns
  is still held to their areas, so the panel opened on Pricing answers for
  Pricing's settings and counts the rest as not visible.

  ## Panel behavior

  Ask floats over the page in the same responsive panel as Notifications.
  Close it with Escape, its close button or a click outside. The sticky
  LiveView keeps the question and answer when the panel closes.
  """

  use IxwayWeb, :live_view

  alias IxwayWeb.{AskPanel, UserAuth}

  # A location is a path and a query string; anything longer is not one
  # `IxwayWeb.AskContext` would read, and there is no reason to hold it.
  @max_location 2_048

  @impl true
  def mount(_params, session, socket) do
    {socket, result} = UserAuth.mount_browser_session(socket, session)

    {scope, toolset} =
      case result do
        {:ok, scope, _deadlines} -> admit(scope)
        _ -> {nil, nil}
      end

    {:ok,
     socket
     |> assign(:current_scope, scope)
     |> assign(:user, scope && scope.user)
     |> assign(:toolset, toolset)
     |> assign(:open, false)
     |> assign(:opened, false)
     |> assign(:ask_panel_id, "ask-drawer-panel")
     |> assign(:location, nil)
     |> assign(:context, nil)
     |> IxwayWeb.PlatformUsagePolicy.attach()
     |> IxwayWeb.AccessPolicy.attach(session), layout: false}
  end

  defp admit(scope) do
    cond do
      IxwayWeb.AccessPolicy.full_dashboard?(scope) -> {scope, :full}
      IxwayWeb.AccessPolicy.configure_any?(scope) -> {scope, :configure}
      true -> {nil, nil}
    end
  end

  @impl true
  def handle_event("open", params, socket) do
    if here?(socket, location(params)) do
      {:noreply,
       socket
       |> assign(:open, true)
       |> assign(:opened, true)
       |> assign(:location, location(params))
       |> assign(:context, context(params))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("location", params, %{assigns: %{open: true}} = socket) do
    location = location(params)

    if here?(socket, location),
      do: {:noreply, assign(socket, location: location, context: context(params))},
      else: {:noreply, assign(socket, :open, false)}
  end

  def handle_event("location", _params, socket), do: {:noreply, socket}

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, :open, false)}

  defp location(%{"location" => location})
       when is_binary(location) and byte_size(location) <= @max_location,
       do: location

  defp location(_params), do: nil

  # Whether the panel may be open at `location`: anywhere for an org-wide
  # reader; for a Configure-only reader, only on a Configure area they may
  # open, derived from the address the way the context is.
  defp here?(%{assigns: %{toolset: :full}}, _location), do: true

  defp here?(%{assigns: %{toolset: :configure}} = socket, location) do
    case IxwayWeb.AskContext.derive(location) do
      %{area: area} when is_binary(area) ->
        IxwayWeb.AccessPolicy.configure_area?(area, socket.assigns.current_scope)

      _not_configure ->
        false
    end
  end

  defp here?(_socket, _location), do: false

  # What the current page attached: a few short scalars,
  # shown as a chip. Display only until `AskPanel` takes it; nothing here is
  # trusted as data about the page, which is still derived from `location`.
  defp context(%{"context" => %{} = context}) do
    context =
      for {key, value} <- Enum.take(context, 8),
          is_binary(key) and (is_binary(value) or is_number(value)),
          into: %{},
          do: {String.slice(key, 0, 40), value |> to_string() |> String.slice(0, 120)}

    if map_size(context) > 0, do: context
  end

  defp context(_params), do: nil

  defp context_label(%{"label" => label}), do: label
  defp context_label(context), do: context |> Map.values() |> Enum.join(" · ")

  @impl true
  def render(assigns) do
    ~H"""
    <aside
      :if={@user}
      id="ask-drawer"
      phx-hook=".AskDrawer"
      aria-labelledby="ask-drawer-title"
      data-open={@open}
      role="dialog"
      aria-modal="false"
      phx-click-away={@open && "close"}
      class={
        if @open, do: "tayori-panel gap-4 overflow-y-auto! border border-base-300 p-4", else: "hidden"
      }
    >
      <header class="flex items-start justify-between gap-2">
        <div class="min-w-0">
          <h2 id="ask-drawer-title" tabindex="-1" class="text-lg font-semibold outline-none">
            Ask about this page
          </h2>
          <p :if={@toolset == :full} class="text-xs text-base-content/60">
            The same Ask as the full page, told where you are. Every claim cites a query or a doc section.
          </p>
          <p :if={@toolset == :configure} class="text-xs text-base-content/60">
            Answers from the guide and your areas' settings. Every claim cites a doc section or a setting.
          </p>
        </div>
        <div class="flex shrink-0 items-center gap-1">
          <.link
            :if={@toolset == :full}
            id="ask-drawer-full"
            navigate={~p"/ask"}
            class="btn btn-ghost btn-xs"
          >
            Full page
          </.link>
          <button
            id="ask-drawer-close"
            type="button"
            class="btn btn-square btn-ghost btn-sm"
            phx-click={JS.push("close") |> JS.focus(to: "#search-ask-open")}
            aria-label="Close Ask"
          >
            <.icon name="hero-x-mark" class="size-5" />
          </button>
        </div>
      </header>

      <p
        :if={@context}
        id="ask-drawer-attached"
        class="ix-chip self-start font-mono text-xs"
        title="Attached from the page"
      >
        <span class="ix-chip-key">Attached</span>
        {context_label(@context)}
      </p>

      <.live_component
        :if={@opened}
        module={AskPanel}
        id={@ask_panel_id}
        dom_id="ask-drawer-panel"
        prefix="ask-drawer"
        mode={:drawer}
        toolset={@toolset}
        user={@user}
        location={@location}
      />

      <script :type={Phoenix.LiveView.ColocatedHook} name=".AskDrawer">
        // The heading supplies a display chip. The server derives the model's
        // authorized context separately from the location.
        const pageContext = () => {
          const heading = document.querySelector("#main-content [data-page-ask-context]")
          return heading ? JSON.parse(heading.dataset.pageAskContext) : null
        }

        const at = (href) => {
          const url = new URL(href || window.location.href, window.location.origin)
          return url.pathname + url.search
        }

        export default {
          open() { return this.el.hasAttribute("data-open") },

          mounted() {
            // Into the box when there is one; onto the heading when Ask is
            // not set up and the panel holds only a link.
            this.onOpen = (event) => {
              this.pushEvent("open", {location: at(), context: pageContext()}, () => {
                const target =
                  document.getElementById("ask-drawer-question") ||
                  document.getElementById("ask-drawer-title")
                if (target && typeof event.detail?.question === "string" && target.tagName === "TEXTAREA") {
                  target.value = event.detail.question.slice(0, 2000)
                  target.dispatchEvent(new Event("input", {bubbles: true}))
                }
                if (target) target.focus()
              })
            }

            // Every history change — a live navigation, a filter's
            // push_patch, back and forward — so the context follows the page
            // while the panel stays open.
            this.onNavigate = (event) => {
              if (!this.open()) return
              // History traversal announces its URL before the destination is
              // patched in. Its heading supplies the chip when it mounts or updates.
              const location = at(event.detail?.href)
              const context = event.detail?.pop ? null : pageContext()
              this.pushEvent("location", {location, context})
            }

            // Nested dialogs and popovers get the first opportunity to consume Escape.
            this.onKey = (event) => {
              if (event.key === "Escape" && !event.defaultPrevented && this.open()) {
                this.pushEvent("close", {})
                const opener = document.getElementById("search-ask-open")
                if (opener) opener.focus()
              }
            }

            this.el.addEventListener("ixway:ask-open", this.onOpen)
            window.addEventListener("ixway:page-ask-context", this.onNavigate)
            window.addEventListener("phx:navigate", this.onNavigate)
            window.addEventListener("keydown", this.onKey)
          },
          destroyed() {
            this.el.removeEventListener("ixway:ask-open", this.onOpen)
            window.removeEventListener("ixway:page-ask-context", this.onNavigate)
            window.removeEventListener("phx:navigate", this.onNavigate)
            window.removeEventListener("keydown", this.onKey)
          }
        }
      </script>
    </aside>
    """
  end
end
