defmodule IxwayWeb.Configure.OrgUnassigned do
  @moduledoc """
  Settings › Organization › Unassigned Activity: identities seen in the last
  thirty days that belong to no person (`Ixway.Org.unclaimed_identities/1`),
  by spend. Assigning one to a person links it to them, and its spend, past
  and future, then counts as theirs: attribution is resolved when a report is
  read (ADR-0065).
  """

  use IxwayWeb, :html

  import IxwayWeb.DashboardComponents, only: [editor_surface: 1, panel: 1]
  import IxwayWeb.DashboardMetrics, only: [money: 1]

  alias Ixway.Org
  alias Ixway.Repo
  alias IxwayWeb.Configure.{OrganizationArea, OrgDirectory}
  alias IxwayWeb.Controls
  alias IxwayWeb.Drill
  alias IxwayWeb.TimeText
  alias Phoenix.LiveView.JS

  @read_events ~w(org_assign_open)
  @write_events ~w(org_assign_identity)

  @doc "Every command the tab answers."
  @spec events() :: [String.t()]
  def events, do: @read_events ++ @write_events

  @doc "The commands that change nothing."
  @spec read_events() :: [String.t()]
  def read_events, do: @read_events

  attr :page, :map, required: true
  attr :ui, :map, required: true
  attr :can_manage, :boolean, required: true

  @doc "The Unassigned Activity tab."
  @spec tab(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tab(assigns) do
    assigns = assign(assigns, :days, OrgDirectory.window_days())

    ~H"""
    <.panel
      id="org-unassigned-panel"
      title="Unassigned Activity"
      subtitle={"The last #{@days} days, by spend"}
    >
      <:info label="About unassigned activity">
        Assign an identity to a person and its spend, past and future, counts as theirs. An identity is what a request carries about who sent it: a client's user id, a Claude account, an inference key or an application name.
      </:info>
      <div class="flex flex-wrap items-baseline gap-x-2 px-4 py-3 text-sm text-muted">
        <p id="org-unassigned-intro">Activity from identities that aren't linked to anyone.</p>
        <.link
          id="org-unassigned-workforce"
          navigate={Drill.to({:principal, Org.unattributed_value()}, %{via: :settings})}
          class="link"
        >
          Open unattributed spend on Workforce
        </.link>
      </div>
      <p :if={@page.unassigned == []} id="org-unassigned-empty" class="px-4 py-6 text-sm text-muted">
        All activity is attributed.
      </p>
      <div :if={@page.unassigned != []} class="overflow-x-auto">
        <%!-- sort: none — ranked by spend, the order that says what to assign first --%>
        <%!-- drill: none — no per-identity request view exists; the intro links Workforce's unattributed spend --%>
        <table id="org-unassigned" class="table table-sm">
          <thead>
            <tr>
              <th>Identity</th>
              <th class="text-right">Requests</th>
              <th class="text-right">Spend</th>
              <th>{IxwayWeb.Terms.measure(:last_activity)}</th>
              <th><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @page.unassigned} id={row_id(row)}>
              <td>
                <span>{OrgDirectory.identity_kind(row.kind)}</span>
                <.link
                  id={row_id(row) <> "-assign-link"}
                  data-row-link
                  phx-click="org_assign_open"
                  phx-value-kind={row.kind}
                  phx-value-value={row.value}
                  class="link link-hover block max-w-80 truncate font-mono text-xs"
                  title={row.value}
                >
                  {row.value}
                </.link>
              </td>
              <td class="text-right tabular-nums">{OrgDirectory.requests_text(row)}</td>
              <td class="text-right tabular-nums">
                <.money
                  amount={OrgDirectory.spend_amount(row)}
                  unpriced={OrgDirectory.spend_unpriced?(row)}
                />
              </td>
              <td class="whitespace-nowrap">{TimeText.display(row.last_seen, :short)}</td>
              <td class="text-right">
                <Controls.row_menu id={row_id(row) <> "-menu"} label={"Actions for #{row.value}"}>
                  <:item
                    id={row_id(row) <> "-menu-assign"}
                    label="Assign to person…"
                    icon="hero-user-plus"
                    click="org_assign_open"
                    values={%{kind: row.kind, value: row.value}}
                    disabled={!@can_manage}
                  />
                </Controls.row_menu>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </.panel>

    <.assign_dialog
      :if={match?(%{kind: :assign}, @ui.dialog)}
      dialog={@ui.dialog}
      error={@ui.error}
      page={@page}
      can_manage={@can_manage}
    />
    """
  end

  attr :dialog, :map, required: true
  attr :error, :string, default: nil
  attr :page, :map, required: true
  attr :can_manage, :boolean, required: true

  defp assign_dialog(assigns) do
    assigns =
      assign(
        assigns,
        :people,
        for(
          row <- assigns.page.people,
          row.principal.status == "active",
          do: {row.principal.display_name, row.principal.id, row.unit_label}
        )
      )

    ~H"""
    <.editor_surface
      id="org-assign-dialog"
      title="Assign to a Person"
      subtitle={"#{OrgDirectory.identity_kind(@dialog.identity_kind)} #{@dialog.value}"}
      cancel={JS.push("org_cancel")}
      error={@error}
      narrow
    >
      <.form for={%{}} as={:assign} id="assign-form" phx-submit="org_assign_identity">
        <fieldset disabled={!@can_manage} class="grid gap-3">
          <Controls.field_picker
            id="assign-person"
            name="assign[principal_id]"
            label="Person"
            prompt="Choose a person"
            options={@people}
          />
          <label class="fieldset ix-field mb-2" for="assign-new-name">
            <span class="label ix-label mb-1">Or add a new person</span>
            <input
              id="assign-new-name"
              type="text"
              name="assign[new_name]"
              placeholder="Their name"
              autocomplete="off"
              class="input input-sm w-full max-w-lg"
            />
          </label>
          <p class="text-sm text-muted">
            Its spend, past and future, counts as theirs from the next read.
          </p>
          <div>
            <button id="assign-save" class="btn btn-primary btn-sm">Assign</button>
          </div>
        </fieldset>
      </.form>
    </.editor_surface>
    """
  end

  defp row_id(row), do: "unassigned-#{:erlang.phash2({row.kind, row.value})}"

  ## Commands

  @doc "Opens or submits the assignment of an observed identity to a principal."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("org_assign_open", %{"kind" => kind, "value" => value}, socket) do
    {:noreply,
     OrganizationArea.open_dialog(socket, %{kind: :assign, identity_kind: kind, value: value})}
  end

  def handle_event("org_assign_identity", %{"assign" => params}, socket) do
    case socket.assigns.org_ui.dialog do
      %{kind: :assign, identity_kind: kind, value: value} ->
        scope = socket.assigns.current_scope
        result = Repo.transaction(fn -> assign(scope, params, kind, value) end)
        OrganizationArea.written(socket, result, "Assigned #{value}")

      _no_dialog ->
        {:noreply, socket}
    end
  end

  defp assign(scope, params, kind, value) do
    with {:ok, principal_id} <- person(scope, params),
         {:ok, identity} <-
           Org.claim_identity(scope, %{
             "principal_id" => principal_id,
             "kind" => kind,
             "value" => value,
             "source" => "manual"
           }) do
      identity
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # A new name wins over a choice: typing one is the more deliberate act.
  defp person(scope, params) do
    case {String.trim(params["new_name"] || ""), params["principal_id"]} do
      {"", id} when id in [nil, ""] ->
        {:error, "Choose a person, or name a new one."}

      {"", id} ->
        {:ok, id}

      {name, _id} ->
        with {:ok, principal} <-
               Org.create_principal(scope, %{"display_name" => name, "kind" => "human"}),
             do: {:ok, principal.id}
    end
  end
end
