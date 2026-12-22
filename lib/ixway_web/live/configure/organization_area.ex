defmodule IxwayWeb.Configure.OrganizationArea do
  @moduledoc """
  Settings › Organization: units, people and unassigned activity, one tab
  each over the same directory (`IxwayWeb.Configure.OrgUnits`,
  `IxwayWeb.Configure.OrgPeople`, `IxwayWeb.Configure.OrgUnassigned`).

  This module owns the area's state and loads; each tab module owns its
  markup and its commands. The page's data (`IxwayWeb.Configure.OrgDirectory`)
  is read when the area opens and after every write, never per row.

  Every write goes through `Ixway.Org`'s `%Scope{}`-taking functions, which
  ask the caller's authority again. Opening a dialog, filtering and expanding
  are reads (`read_events/0`), so a reader without `configure_organization`
  can look at a unit or a person; the dialog's fields and every write action
  are disabled for them.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3]

  alias IxwayWeb.Configure.{OrgDirectory, OrgImport, OrgPeople, OrgUnassigned, OrgUnits}

  @behaviour IxwayWeb.Configure.Area

  @tabs [OrgUnits, OrgPeople, OrgUnassigned, OrgImport]

  @impl true
  def tab(assigns) do
    ~H"""
    <div id="people-directory" class="min-w-0">
      <OrgUnits.tab
        :if={@tab == "units"}
        page={@org_page}
        ui={@org_ui}
        can_manage={@can_manage_configuration}
      />
      <OrgPeople.tab
        :if={@tab == "people"}
        page={@org_page}
        ui={@org_ui}
        can_manage={@can_manage_configuration}
      />
      <OrgUnassigned.tab
        :if={@tab == "unassigned"}
        page={@org_page}
        ui={@org_ui}
        can_manage={@can_manage_configuration}
      />
      <OrgImport.dialog
        :if={match?(%{kind: :import}, @org_ui.dialog)}
        dialog={@org_ui.dialog}
        error={@org_ui.error}
        uploads={@uploads}
        can_manage={@can_manage_configuration}
      />
    </div>
    """
  end

  @impl true
  def events, do: ["org_cancel" | Enum.flat_map(@tabs, & &1.events())]

  @doc "The commands that change nothing: dialogs, filters, expanding a unit."
  @spec read_events() :: [String.t()]
  def read_events, do: ["org_cancel" | Enum.flat_map(@tabs, & &1.read_events())]

  @impl true
  def handle_event("org_cancel", _params, socket), do: {:noreply, close_dialog(socket)}

  def handle_event(event, params, socket) do
    Enum.find(@tabs, &(event in &1.events())).handle_event(event, params, socket)
  end

  @doc "The area's state before it is opened: no dialog, default filters."
  @spec init(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    socket
    |> assign(:org_page, OrgDirectory.empty())
    |> assign(:org_ui, %{
      expanded: nil,
      dialog: nil,
      draft: %{},
      error: nil,
      people_filter: OrgPeople.default_filter(),
      people_sort: {:name, :asc}
    })
  end

  @doc "Reads the page when the area opens."
  @spec open(Phoenix.LiveView.Socket.t(), slug :: String.t()) ::
          Phoenix.LiveView.Socket.t()
  def open(socket, "organization"), do: socket |> close_dialog() |> read_page()
  def open(socket, _slug), do: socket

  @doc "Refreshes the directory after an organization change."
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(%{assigns: %{area: "organization"}} = socket), do: read_page(socket)
  def load(socket), do: socket

  defp read_page(socket) do
    page = OrgDirectory.read(socket.assigns.current_scope)
    ui = socket.assigns.org_ui

    # Expanded by default: every parent while the tree is small enough to
    # read whole, otherwise the top level only.
    expanded =
      ui.expanded ||
        if length(page.units) < 15,
          do: page.units |> Enum.filter(&(&1.child_ids != [])) |> MapSet.new(& &1.unit.id),
          else: page.units |> Enum.filter(&(&1.depth == 0)) |> MapSet.new(& &1.unit.id)

    socket
    |> assign(:org_page, page)
    |> assign(:org_ui, %{ui | expanded: expanded})
  end

  @doc "Changes the area's UI state."
  @spec update_ui(Phoenix.LiveView.Socket.t(), (map() -> map())) :: Phoenix.LiveView.Socket.t()
  def update_ui(socket, fun), do: assign(socket, :org_ui, fun.(socket.assigns.org_ui))

  @doc "Opens a dialog (`%{kind: …}`) with a fresh draft."
  @spec open_dialog(Phoenix.LiveView.Socket.t(), dialog :: map(), draft :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open_dialog(socket, dialog, draft \\ %{}),
    do: update_ui(socket, &%{&1 | dialog: dialog, draft: draft, error: nil})

  @doc "Closes the open dialog and drops its draft."
  @spec close_dialog(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close_dialog(socket), do: update_ui(socket, &%{&1 | dialog: nil, draft: %{}, error: nil})

  @doc """
  Finishes a write. A success closes the dialog (unless `keep_open: true`),
  flashes and reloads; a refusal keeps the dialog open with the reason in
  it, or flashes the reason when no dialog is open.
  """
  @spec written(Phoenix.LiveView.Socket.t(), result :: term(), success :: String.t(), keyword()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def written(socket, result, success, opts \\ [])

  def written(socket, {:ok, _}, success, opts) do
    socket =
      if opts[:keep_open],
        do: update_ui(socket, &%{&1 | error: nil}),
        else: close_dialog(socket)

    {:noreply, socket |> put_flash(:info, success) |> load()}
  end

  def written(socket, {:error, reason}, _success, _opts) do
    message = refusal(reason)

    if socket.assigns.org_ui.dialog,
      do: {:noreply, update_ui(socket, &%{&1 | error: message})},
      else: {:noreply, socket |> put_flash(:error, message) |> load()}
  end

  @doc "A refusal in words."
  @spec refusal(term()) :: String.t()
  def refusal(:forbidden), do: "Your role cannot change the organization."
  def refusal(:not_found), do: "That no longer exists."
  def refusal(message) when is_binary(message), do: message

  def refusal(%Ecto.Changeset{} = changeset) do
    changeset
    |> IxwayWeb.ChangesetErrors.to_map()
    |> Enum.map_join("; ", fn {field, messages} ->
      "#{field_label(to_string(field))} #{Enum.join(messages, ", ")}"
    end)
  end

  @field_labels %{
    "parent_id" => "Parent",
    "org_unit_id" => "Unit",
    "principal_id" => "Person",
    "display_name" => "Name",
    "name" => "Name",
    "path" => "A unit with this name",
    "external_ref" => "Email or handle",
    "user_id" => "Sign-in account",
    "value" => "This identity",
    "kind" => "Kind"
  }

  defp field_label(field), do: Map.get(@field_labels, field, String.replace(field, "_", " "))
end
