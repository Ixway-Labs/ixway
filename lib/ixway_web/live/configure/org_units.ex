defmodule IxwayWeb.Configure.OrgUnits do
  @moduledoc """
  Settings › Organization › Units: the reporting tree as one table whose
  rows expand in place, with each unit's members and thirty days of spend.

  A row's click opens its Edit unit dialog (name, kind, parent and whether
  its member list is full); everything else a row offers is in its ⋯ menu.
  People are placed in units from the People tab, not here.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [push_patch: 2]
  import IxwayWeb.DashboardComponents, only: [editor_surface: 1, info: 1, panel: 1]
  import IxwayWeb.DashboardMetrics, only: [money: 1]

  alias Ixway.Org
  alias IxwayWeb.{Charts, Configure}
  alias IxwayWeb.Configure.{OrganizationArea, OrgDirectory, OrgImport, OrgPeople}
  alias IxwayWeb.Controls
  alias IxwayWeb.Drill
  alias Phoenix.LiveView.JS

  @adoption "People in the unit and its sub-units who used AI in the last 30 days, of everyone listed in them. ixway sees only people who send requests, so it cannot count the ones who don't: turn it on from a unit's ⋯ menu once everyone is listed."

  @read_events ~w(org_toggle_unit org_new_unit org_edit_unit org_unit_members org_adoption_open)
  @write_events ~w(org_save_unit org_retire_unit org_reactivate_unit org_show_adoption org_hide_adoption)

  @doc "Every command the tab answers."
  @spec events() :: [String.t()]
  def events, do: @read_events ++ @write_events

  @doc "The commands that change nothing."
  @spec read_events() :: [String.t()]
  def read_events, do: @read_events

  attr :page, :map, required: true
  attr :ui, :map, required: true
  attr :can_manage, :boolean, required: true

  @doc "The Units tab."
  @spec tab(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tab(assigns) do
    assigns =
      assign(assigns,
        rows: visible(assigns.page.units, assigns.ui.expanded),
        adoption: @adoption,
        days: OrgDirectory.window_days()
      )

    ~H"""
    <.panel
      id="org-units-panel"
      title="Units"
      subtitle={"Your reporting tree · last #{@days} days"}
    >
      <:info label="About units">
        Units are the teams and departments spend is reported by. Place people in them on the People tab.
      </:info>
      <:actions>
        <OrgImport.button disabled={!@can_manage} />
        <Controls.add_button
          id="org-unit-add"
          label="Add unit"
          click="org_new_unit"
          disabled={!@can_manage}
        />
      </:actions>
      <p :if={@page.units == []} id="org-units-empty" class="px-4 py-6 text-sm text-muted">
        No units yet. Add the teams and departments you want spend reported by.
      </p>
      <div :if={@page.units != []} class="overflow-x-auto">
        <%!-- sort: none — tree order: children sit under their parent --%>
        <table id="org-units" class="table table-sm">
          <thead>
            <tr>
              <th>Name</th>
              <th>Kind</th>
              <th class="text-right" title="People and agents placed directly in the unit">
                Members
              </th>
              <th class="text-right" title={"Last #{@days} days, including sub-units"}>
                Spend
              </th>
              <th class="text-right" title={"Last #{@days} days, including sub-units"}>
                Requests
              </th>
              <th>
                <span class="inline-flex items-center gap-1">
                  Adoption
                  <.info id="org-units-adoption-info" label="About adoption">{@adoption}</.info>
                </span>
              </th>
              <th><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={row <- @rows}
              id={"unit-#{row.unit.id}"}
              class={row.unit.status == "retired" && "text-base-content/60"}
            >
              <td>
                <div
                  class="flex min-w-0 items-center gap-1"
                  style={"padding-left: #{row.depth * 1.25}rem"}
                >
                  <button
                    :if={row.child_ids != []}
                    id={"unit-#{row.unit.id}-toggle"}
                    type="button"
                    class="btn btn-ghost btn-xs btn-square"
                    phx-click="org_toggle_unit"
                    phx-value-id={row.unit.id}
                    aria-expanded={to_string(MapSet.member?(@ui.expanded, row.unit.id))}
                    aria-label={
                      if MapSet.member?(@ui.expanded, row.unit.id),
                        do: "Hide the sub-units of #{row.unit.name}",
                        else: "Show the sub-units of #{row.unit.name}"
                    }
                  >
                    <.icon
                      name={
                        if MapSet.member?(@ui.expanded, row.unit.id),
                          do: "hero-chevron-down",
                          else: "hero-chevron-right"
                      }
                      class="size-4"
                    />
                  </button>
                  <span
                    :if={row.child_ids == []}
                    class="inline-block size-6 shrink-0"
                    aria-hidden="true"
                  ></span>
                  <.link
                    id={"unit-#{row.unit.id}-edit"}
                    data-row-link
                    phx-click="org_edit_unit"
                    phx-value-id={row.unit.id}
                    class="link link-hover truncate font-medium"
                  >
                    {row.unit.name}
                  </.link>
                  <span :if={row.unit.status == "retired"} class="badge badge-ghost badge-sm">
                    Retired
                  </span>
                </div>
              </td>
              <td>{OrgDirectory.unit_kind(row.unit.kind)}</td>
              <td class="text-right tabular-nums" id={"unit-#{row.unit.id}-members"}>
                {row.members}
                <p :if={row.members_incl != row.members} class="whitespace-nowrap text-xs text-muted">
                  {row.members_incl} incl. sub-units
                </p>
              </td>
              <td class="text-right tabular-nums" id={"unit-#{row.unit.id}-spend"}>
                <.money
                  amount={OrgDirectory.spend_amount(row.totals)}
                  unpriced={OrgDirectory.spend_unpriced?(row.totals)}
                />
                <%!-- The unit's share of the organization's spend, as the shared
                      meter's part-of-a-whole form: it is not a limit, so it never warns. --%>
                <%= if share = OrgDirectory.spend_share(row.totals, @page.spend_total) do %>
                  <div
                    class="ml-auto mt-1"
                    title={"#{OrgDirectory.share_text(share)}: this unit and its sub-units, of the organization's last #{@days} days"}
                  >
                    <Charts.meter
                      id={"unit-#{row.unit.id}-share"}
                      label="Share"
                      value={Float.round(share, 1)}
                      limit={100}
                      unit={:percent}
                      share
                      of="of spend"
                      size={:compact}
                    />
                  </div>
                <% end %>
              </td>
              <td class="text-right tabular-nums" id={"unit-#{row.unit.id}-requests"}>
                {OrgDirectory.requests_text(row.totals)}
              </td>
              <td id={"unit-#{row.unit.id}-adoption"} class="whitespace-nowrap tabular-nums">
                <%= cond do %>
                  <% row.members_incl == 0 -> %>
                    —
                  <% row.unit.roster_complete -> %>
                    {row.active} of {row.members_incl}
                  <% true -> %>
                    <span
                      class="text-muted"
                      title="Turn on from the ⋯ menu once everyone is listed."
                    >
                      Off
                    </span>
                <% end %>
              </td>
              <td class="text-right">
                <Controls.row_menu
                  id={"unit-#{row.unit.id}-menu"}
                  label={"Actions for #{row.unit.name}"}
                >
                  <:item
                    id={"unit-#{row.unit.id}-menu-edit"}
                    label="Edit"
                    icon="hero-pencil-square"
                    click="org_edit_unit"
                    values={%{id: row.unit.id}}
                  />
                  <:item
                    id={"unit-#{row.unit.id}-menu-add-sub"}
                    label="Add sub-unit…"
                    icon="hero-plus"
                    click="org_new_unit"
                    values={%{parent_id: row.unit.id}}
                    disabled={!@can_manage}
                  />
                  <:item
                    id={"unit-#{row.unit.id}-menu-members"}
                    label="View members"
                    icon="hero-users"
                    click="org_unit_members"
                    values={%{id: row.unit.id}}
                  />
                  <:item
                    id={"unit-#{row.unit.id}-menu-workforce"}
                    label="Open on Workforce"
                    icon="hero-magnifying-glass"
                    navigate={Drill.to({:org_unit, row.unit.id}, %{via: :settings})}
                  />
                  <:item
                    :if={!row.unit.roster_complete}
                    id={"unit-#{row.unit.id}-menu-adoption"}
                    label={
                      if row.members_incl == 0,
                        do: "Show AI adoption (add people first)",
                        else: "Show AI adoption…"
                    }
                    icon="hero-chart-pie"
                    click="org_adoption_open"
                    values={%{id: row.unit.id}}
                    disabled={row.members_incl == 0}
                  />
                  <:item
                    :if={row.unit.roster_complete}
                    id={"unit-#{row.unit.id}-menu-hide-adoption"}
                    label="Hide AI adoption"
                    icon="hero-eye-slash"
                    click="org_hide_adoption"
                    values={%{id: row.unit.id}}
                    confirm={"Stop showing adoption for #{row.unit.name}?"}
                    disabled={!@can_manage}
                  />
                  <:item
                    :if={row.unit.status == "active"}
                    id={"unit-#{row.unit.id}-menu-retire"}
                    label="Retire unit"
                    icon="hero-archive-box"
                    click="org_retire_unit"
                    values={%{id: row.unit.id}}
                    danger
                    confirm={"Retire #{row.unit.name}? Its history stays; its members stay placed until you move them."}
                    disabled={!@can_manage}
                  />
                  <:item
                    :if={row.unit.status == "retired"}
                    id={"unit-#{row.unit.id}-menu-reactivate"}
                    label="Reactivate unit"
                    icon="hero-arrow-uturn-left"
                    click="org_reactivate_unit"
                    values={%{id: row.unit.id}}
                    disabled={!@can_manage}
                  />
                </Controls.row_menu>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </.panel>

    <.adoption_dialog
      :if={match?(%{kind: :adoption}, @ui.dialog)}
      row={Enum.find(@page.units, &(&1.unit.id == @ui.dialog.id))}
      error={@ui.error}
      can_manage={@can_manage}
    />

    <.unit_dialog
      :if={match?(%{kind: :unit}, @ui.dialog)}
      dialog={@ui.dialog}
      draft={@ui.draft}
      error={@ui.error}
      page={@page}
      can_manage={@can_manage}
    />
    """
  end

  attr :dialog, :map, required: true
  attr :draft, :map, required: true
  attr :error, :string, default: nil
  attr :page, :map, required: true
  attr :can_manage, :boolean, required: true

  defp unit_dialog(assigns) do
    unit =
      assigns.dialog.id &&
        Enum.find_value(assigns.page.units, &(&1.unit.id == assigns.dialog.id && &1.unit))

    assigns =
      assign(assigns,
        unit: unit,
        parents: parent_options(assigns.page, unit),
        kinds: Enum.map(OrgDirectory.unit_kinds(), fn {value, word} -> {word, value} end)
      )

    ~H"""
    <.editor_surface
      id="org-unit-dialog"
      title={if @unit, do: "Edit #{@unit.name}", else: "Add a Unit"}
      subtitle={@unit && @page.unit_labels[@unit.id]}
      cancel={JS.push("org_cancel")}
      error={@error}
      narrow
    >
      <.form for={%{}} as={:unit} id="unit-form" phx-submit="org_save_unit">
        <fieldset disabled={!@can_manage} class="grid gap-3">
          <label class="fieldset ix-field mb-2" for="unit-name">
            <span class="label ix-label mb-1">Name</span>
            <input
              id="unit-name"
              type="text"
              name="unit[name]"
              value={@draft["name"]}
              required
              autocomplete="off"
              class="input input-sm w-full max-w-lg"
            />
          </label>
          <Controls.field_picker
            id="unit-kind"
            name="unit[kind]"
            value={@draft["kind"]}
            label="Kind"
            options={@kinds}
          />
          <Controls.field_picker
            id="unit-parent"
            name="unit[parent_id]"
            value={@draft["parent_id"] || ""}
            label="Parent"
            options={[{"None: a top-level unit", ""} | @parents]}
          />
          <div>
            <button id="unit-save" class="btn btn-primary btn-sm">
              {if @unit, do: "Save unit", else: "Add unit"}
            </button>
          </div>
        </fieldset>
      </.form>
    </.editor_surface>
    """
  end

  attr :row, :map, required: true
  attr :error, :string, default: nil
  attr :can_manage, :boolean, required: true

  # Asked when the reader turns adoption on, with the count in front of
  # them: whether the unit's list is complete is a question only they can
  # answer, and only once people are listed.
  defp adoption_dialog(assigns) do
    ~H"""
    <.editor_surface
      :if={@row}
      id="unit-adoption-dialog"
      title={"Show AI Adoption for #{@row.unit.name}?"}
      cancel={JS.push("org_cancel")}
      cancel_label="Not yet"
      error={@error}
      narrow
    >
      <p id="unit-adoption-count">
        {@row.unit.name} lists {@row.members_incl} {if @row.members_incl == 1,
          do: "person",
          else: "people"}. Is that everyone in it, including people who don't use AI yet?
      </p>
      <p class="mt-1 text-sm text-muted">
        Adoption is shown as how many of them use AI. If someone's missing, add them under People first.
      </p>
      <button
        id="unit-adoption-yes"
        type="button"
        class="btn btn-primary btn-sm mt-4"
        phx-click="org_show_adoption"
        disabled={!@can_manage}
      >
        Yes, show adoption
      </button>
    </.editor_surface>
    """
  end

  # A unit may hang from any active unit but itself and its own sub-units.
  defp parent_options(page, unit) do
    page.units
    |> Enum.reject(fn row ->
      row.unit.status != "active" or
        (unit && (row.unit.id == unit.id or String.starts_with?(row.unit.path, unit.path <> "/")))
    end)
    |> Enum.map(&{&1.label, &1.unit.id})
  end

  # A row shows while every unit above it is expanded. The rows are in tree
  # order, so one pass sees each parent before its children.
  defp visible(rows, expanded) do
    {shown, _open} =
      Enum.reduce(rows, {[], MapSet.new()}, fn row, {shown, open} ->
        if row.depth == 0 or MapSet.member?(open, row.unit.parent_id),
          do: {[row | shown], open_if(open, expanded, row.unit.id)},
          else: {shown, open}
      end)

    Enum.reverse(shown)
  end

  defp open_if(open, expanded, id),
    do: if(MapSet.member?(expanded, id), do: MapSet.put(open, id), else: open)

  ## Commands

  @doc "Handles unit navigation, changes to the reporting tree and adoption visibility."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("org_toggle_unit", %{"id" => id}, socket) do
    {:noreply,
     OrganizationArea.update_ui(socket, fn ui ->
       expanded =
         if MapSet.member?(ui.expanded, id),
           do: MapSet.delete(ui.expanded, id),
           else: MapSet.put(ui.expanded, id)

       %{ui | expanded: expanded}
     end)}
  end

  def handle_event("org_new_unit", params, socket) do
    draft = %{
      "kind" => "team",
      "parent_id" => params["parent_id"] || ""
    }

    {:noreply, OrganizationArea.open_dialog(socket, %{kind: :unit, id: nil}, draft)}
  end

  def handle_event("org_edit_unit", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.org_page.units, &(&1.unit.id == id)) do
      nil ->
        {:noreply, socket}

      %{unit: unit} ->
        draft = %{
          "name" => unit.name,
          "kind" => unit.kind,
          "parent_id" => unit.parent_id || ""
        }

        {:noreply, OrganizationArea.open_dialog(socket, %{kind: :unit, id: unit.id}, draft)}
    end
  end

  def handle_event("org_unit_members", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> OrganizationArea.update_ui(
       &%{&1 | people_filter: %{OrgPeople.default_filter() | "unit" => id}}
     )
     |> push_patch(to: Configure.tab_path("organization", "people"))}
  end

  def handle_event("org_save_unit", %{"unit" => params}, socket) do
    scope = socket.assigns.current_scope
    attrs = Map.take(params, ~w(name kind parent_id))
    socket = OrganizationArea.update_ui(socket, &%{&1 | draft: params})

    case socket.assigns.org_ui.dialog do
      %{kind: :unit, id: nil} ->
        result = Org.create_unit(scope, attrs)
        socket = expand(socket, result)
        OrganizationArea.written(socket, result, "Added #{params["name"]}")

      %{kind: :unit, id: id} ->
        OrganizationArea.written(
          socket,
          Org.update_unit(scope, id, attrs),
          "Saved #{params["name"]}"
        )

      _no_dialog ->
        {:noreply, socket}
    end
  end

  def handle_event("org_adoption_open", %{"id" => id}, socket),
    do: {:noreply, OrganizationArea.open_dialog(socket, %{kind: :adoption, id: id})}

  # The dialog names the unit, never the event.
  def handle_event("org_show_adoption", _params, socket) do
    case socket.assigns.org_ui.dialog do
      %{kind: :adoption, id: id} ->
        result = Org.update_unit(socket.assigns.current_scope, id, %{roster_complete: true})
        OrganizationArea.written(socket, result, "Showing adoption for #{name(result)}")

      _no_dialog ->
        {:noreply, socket}
    end
  end

  def handle_event("org_hide_adoption", %{"id" => id}, socket) do
    result = Org.update_unit(socket.assigns.current_scope, id, %{roster_complete: false})
    OrganizationArea.written(socket, result, "Stopped showing adoption for #{name(result)}")
  end

  def handle_event("org_retire_unit", %{"id" => id}, socket) do
    result = Org.update_unit(socket.assigns.current_scope, id, %{status: "retired"})
    OrganizationArea.written(socket, result, "Retired #{name(result)}")
  end

  def handle_event("org_reactivate_unit", %{"id" => id}, socket) do
    result = Org.update_unit(socket.assigns.current_scope, id, %{status: "active"})
    OrganizationArea.written(socket, result, "Reactivated #{name(result)}")
  end

  # A new sub-unit shows at once: its parent opens.
  defp expand(socket, {:ok, %{parent_id: parent_id}}) when is_binary(parent_id),
    do:
      OrganizationArea.update_ui(
        socket,
        &%{&1 | expanded: MapSet.put(&1.expanded || MapSet.new(), parent_id)}
      )

  defp expand(socket, _result), do: socket

  defp name({:ok, unit}), do: unit.name
  defp name(_refused), do: ""
end
