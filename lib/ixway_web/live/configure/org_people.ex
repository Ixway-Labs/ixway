defmodule IxwayWeb.Configure.OrgPeople do
  @moduledoc """
  Settings › Organization › People: everyone spend can belong to (people,
  agents and services), each with their unit, sign-in account, linked
  identities and thirty days of spend.

  A row's click opens Edit person, which holds everything about one person:
  their details and unit (a change of unit is a move from today; history
  stays with the old unit), the sign-in account they are (ADR-0215), and the
  identities linked to them. The ⋯ menu names the rest.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3]

  import IxwayWeb.DashboardComponents, only: [editor_surface: 1, panel: 1, sort_header: 1]
  import IxwayWeb.DashboardMetrics, only: [money: 1]

  alias Ixway.Org
  alias Ixway.Repo
  alias IxwayWeb.Configure.{OrganizationArea, OrgDirectory}
  alias IxwayWeb.Controls
  alias IxwayWeb.Drill
  alias Phoenix.LiveView.JS

  @read_events ~w(org_filter_people org_sort_people org_new_person org_edit_person org_change_unit org_draft_person org_identity_form)
  @write_events ~w(org_save_person org_retire_person org_reactivate_person org_link_account org_unlink_account org_link_identity org_release_identity)

  @doc "Every command the tab answers."
  @spec events() :: [String.t()]
  def events, do: @read_events ++ @write_events

  @doc "The commands that change nothing."
  @spec read_events() :: [String.t()]
  def read_events, do: @read_events

  @doc "The People filters before the reader sets any."
  @spec default_filter() :: map()
  def default_filter, do: %{"q" => "", "unit" => "", "kind" => "", "retired" => "false"}

  attr :page, :map, required: true
  attr :ui, :map, required: true
  attr :can_manage, :boolean, required: true

  @doc "The People tab."
  @spec tab(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tab(assigns) do
    filter = assigns.ui.people_filter

    assigns =
      assign(assigns,
        filter: filter,
        sort: assigns.ui.people_sort,
        rows: assigns.page.people |> filtered(filter) |> sorted(assigns.ui.people_sort),
        unit_options: unit_options(assigns.page),
        kind_options:
          Enum.map(OrgDirectory.principal_kinds(), fn {value, word} -> {word, value} end),
        days: OrgDirectory.window_days()
      )

    ~H"""
    <.panel
      id="org-people-panel"
      title="People"
      subtitle={"People, agents, services · #{@days} days"}
    >
      <:info label="About people">
        Every inference key gets an agent. Add the people behind the traffic, place them in a
        unit, and link the identities their tools send. Spend covers the last {@days} days.
      </:info>
      <:actions>
        <Controls.add_button
          id="org-person-add"
          label="Add person"
          click="org_new_person"
          disabled={!@can_manage}
        />
      </:actions>
      <form
        id="org-people-filters"
        phx-change="org_filter_people"
        phx-submit="org_filter_people"
        class="grid gap-x-3 gap-y-1 border-b border-base-300 px-4 py-3 sm:grid-cols-[minmax(0,2fr)_minmax(0,1.5fr)_minmax(0,1fr)_auto] sm:items-end"
      >
        <label class="ix-field mb-2" for="org-people-search">
          <span class="label ix-label mb-1">Search</span>
          <input
            id="org-people-search"
            type="search"
            name="filter[q]"
            value={@filter["q"]}
            placeholder="Name, email or identity"
            autocomplete="off"
            phx-debounce="200"
            class="input input-sm w-full"
          />
        </label>
        <Controls.field_picker
          id="org-people-unit"
          name="filter[unit]"
          multiple
          value={@filter["unit"]}
          label="Unit"
          options={[{"Any unit", ""}, {"No unit", "none"} | @unit_options]}
        />
        <Controls.field_picker
          id="org-people-kind"
          name="filter[kind]"
          multiple
          value={@filter["kind"]}
          label="Kind"
          options={[{"Any kind", ""} | @kind_options]}
        />
        <div class="mb-2 pb-1">
          <Controls.toggle
            id="org-people-retired"
            name="filter[retired]"
            checked={@filter["retired"] == "true"}
            label="Show retired"
          />
        </div>
      </form>
      <div class="overflow-x-auto">
        <table id="org-principals" class="table table-sm">
          <thead>
            <tr>
              <.sort_header
                label="Name"
                field={:name}
                table="org-principals"
                sort={@sort}
                event="org_sort_people"
              />
              <.sort_header
                label="Unit"
                field={:unit}
                table="org-principals"
                sort={@sort}
                event="org_sort_people"
              />
              <th>Sign-in account</th>
              <th class="text-right" title="Linked identities">Identities</th>
              <.sort_header
                label="Spend"
                hint={"Last #{@days} days"}
                field={:spend}
                table="org-principals"
                sort={@sort}
                event="org_sort_people"
                align="right"
              />
              <th><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@rows == []} id="org-people-empty">
              <td colspan="6" class="text-muted">
                {if @page.people == [],
                  do: "No one yet. Minting a key adds its agent; add people with Add person.",
                  else: "No one matches these filters."}
              </td>
            </tr>
            <tr
              :for={row <- @rows}
              id={"principal-#{row.principal.id}"}
              class={row.principal.status == "retired" && "text-base-content/60"}
            >
              <td class="whitespace-nowrap">
                <.link
                  id={"principal-#{row.principal.id}-edit"}
                  data-row-link
                  phx-click="org_edit_person"
                  phx-value-id={row.principal.id}
                  class="link link-hover font-medium"
                >
                  {row.principal.display_name}
                </.link>
                <span class="ml-1 text-xs text-muted">{OrgDirectory.principal_kind(row.principal.kind)}</span>
                <span
                  :if={row.principal.status == "retired"}
                  id={"principal-#{row.principal.id}-status"}
                  class="badge badge-ghost badge-sm ml-1"
                >
                  Retired
                </span>
                <p
                  :if={row.principal.external_ref}
                  class="max-w-44 truncate font-mono text-xs text-muted"
                  title={row.principal.external_ref}
                >
                  {row.principal.external_ref}
                </p>
              </td>
              <td id={"principal-#{row.principal.id}-unit"} title={row.unit_label}>
                <%= if row.unit do %>
                  <span id={"principal-#{row.principal.id}-unit-leaf"} class="block">
                    {row.unit.name}
                  </span>
                  <%!-- The path above the leaf loses its start, never the leaf. --%>
                  <span
                    :if={row.unit_parent_label}
                    id={"principal-#{row.principal.id}-unit-parent"}
                    class="block max-w-36 truncate text-left text-xs text-muted [direction:rtl]"
                    title={row.unit_label}
                  ><bdi>{row.unit_parent_label}</bdi></span>
                <% else %>
                  —
                <% end %>
              </td>
              <td id={"principal-#{row.principal.id}-account"}>
                <span class="block max-w-36 truncate" title={account_title(row.account)}>
                  {account_text(row.account)}
                </span>
              </td>
              <td class="text-right tabular-nums">{length(row.identities)}</td>
              <td class="text-right tabular-nums" id={"principal-#{row.principal.id}-spend"}>
                <.money
                  amount={OrgDirectory.spend_amount(row.totals)}
                  unpriced={OrgDirectory.spend_unpriced?(row.totals)}
                />
              </td>
              <td class="text-right">
                <Controls.row_menu
                  id={"principal-#{row.principal.id}-menu"}
                  label={"Actions for #{row.principal.display_name}"}
                >
                  <:item
                    id={"principal-#{row.principal.id}-menu-edit"}
                    label="Edit"
                    icon="hero-pencil-square"
                    click="org_edit_person"
                    values={%{id: row.principal.id}}
                  />
                  <:item
                    id={"principal-#{row.principal.id}-menu-unit"}
                    label="Change unit…"
                    icon="hero-arrows-right-left"
                    click="org_change_unit"
                    values={%{id: row.principal.id}}
                    disabled={!@can_manage}
                  />
                  <:item
                    id={"principal-#{row.principal.id}-menu-workforce"}
                    label="Open on Workforce"
                    icon="hero-magnifying-glass"
                    navigate={Drill.to({:principal, row.principal.id}, %{via: :settings})}
                  />
                  <:item
                    :if={row.principal.status == "active"}
                    id={"principal-#{row.principal.id}-menu-retire"}
                    label="Retire"
                    icon="hero-archive-box"
                    click="org_retire_person"
                    values={%{id: row.principal.id}}
                    danger
                    confirm={"Retire #{row.principal.display_name}? Their history keeps resolving to them."}
                    disabled={!@can_manage}
                  />
                  <:item
                    :if={row.principal.status == "retired"}
                    id={"principal-#{row.principal.id}-menu-reactivate"}
                    label="Reactivate"
                    icon="hero-arrow-uturn-left"
                    click="org_reactivate_person"
                    values={%{id: row.principal.id}}
                    disabled={!@can_manage}
                  />
                </Controls.row_menu>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </.panel>

    <.person_dialog
      :if={match?(%{kind: :person}, @ui.dialog)}
      dialog={@ui.dialog}
      draft={@ui.draft}
      error={@ui.error}
      page={@page}
      unit_options={@unit_options}
      kind_options={@kind_options}
      can_manage={@can_manage}
    />
    """
  end

  attr :dialog, :map, required: true
  attr :draft, :map, required: true
  attr :error, :string, default: nil
  attr :page, :map, required: true
  attr :unit_options, :list, required: true
  attr :kind_options, :list, required: true
  attr :can_manage, :boolean, required: true

  defp person_dialog(assigns) do
    row =
      assigns.dialog.id && Enum.find(assigns.page.people, &(&1.principal.id == assigns.dialog.id))

    assigns =
      assign(assigns,
        row: row,
        free_accounts:
          for(
            %{principal_id: nil} = account <- assigns.page.accounts,
            do: {account.email, account.id}
          ),
        move: move_text(row, assigns.draft["org_unit_id"], assigns.page.unit_labels),
        title:
          cond do
            is_nil(row) -> "Add a Person"
            assigns.dialog.focus == :unit -> "Change Unit for #{row.principal.display_name}"
            true -> "Edit #{row.principal.display_name}"
          end
      )

    ~H"""
    <.editor_surface
      id="org-person-dialog"
      title={@title}
      subtitle={@row && OrgDirectory.principal_kind(@row.principal.kind)}
      cancel={JS.push("org_cancel")}
      error={@error}
      narrow
    >
      <.form
        for={%{}}
        as={:person}
        id="person-form"
        phx-change="org_draft_person"
        phx-submit="org_save_person"
      >
        <fieldset disabled={!@can_manage} class="grid gap-3">
          <%= if @dialog.focus != :unit do %>
            <label class="fieldset ix-field mb-2" for="person-name">
              <span class="label ix-label mb-1">Name</span>
              <input
                id="person-name"
                type="text"
                name="person[display_name]"
                value={@draft["display_name"]}
                required
                autocomplete="off"
                class="input input-sm w-full max-w-lg"
              />
            </label>
            <Controls.field_picker
              id="person-kind"
              name="person[kind]"
              value={@draft["kind"]}
              label="Kind"
              options={@kind_options}
            />
            <label class="fieldset ix-field mb-2" for="person-ref">
              <span class="label ix-label mb-1">Email or handle (optional)</span>
              <input
                id="person-ref"
                type="text"
                name="person[external_ref]"
                value={@draft["external_ref"]}
                autocomplete="off"
                class="input input-sm w-full max-w-lg"
              />
            </label>
          <% end %>
          <div>
            <Controls.field_picker
              id="person-unit"
              name="person[org_unit_id]"
              value={@draft["org_unit_id"] || ""}
              label="Unit"
              options={[{"No unit", ""} | @unit_options]}
            />
            <p :if={@move} id="person-unit-move" class="text-sm text-muted">{@move}</p>
          </div>
          <Controls.field_picker
            :if={is_nil(@row) and @draft["kind"] in [nil, "human"]}
            id="person-account"
            name="person[user_id]"
            value={@draft["user_id"] || ""}
            label="Sign-in account (optional)"
            options={[{"None", ""} | @free_accounts]}
          />
        </fieldset>
        <div data-editor-actions class="flex justify-end">
          <.button id="person-save" variant="primary" disabled={!@can_manage}>
            {if @row, do: "Save", else: "Add person"}
          </.button>
        </div>
      </.form>

      <%!--
        What the person is linked to acts at once, on its own Link and Unlink,
        so it sits below Save and outside the form Save submits.
      --%>
      <section
        :if={@row && @dialog.focus != :unit}
        id="person-linked"
        aria-labelledby="person-linked-title"
        class="mt-6 space-y-5 rounded-box border border-base-300 p-4"
      >
        <div>
          <h3 id="person-linked-title" class="text-sm font-semibold">Linked Accounts</h3>
          <p id="person-linked-note" class="mt-1 text-xs text-muted">
            Changes here apply immediately.
          </p>
        </div>

        <section id="person-account-section">
          <h4 class="text-sm font-medium">Sign-In Account</h4>
          <%= cond do %>
            <% @row.principal.kind != "human" -> %>
              <p class="mt-1 text-sm text-muted">Only a person can be linked to a sign-in account.</p>
            <% @row.principal.user_id -> %>
              <fieldset disabled={!@can_manage} class="mt-2 flex flex-wrap items-center gap-2">
                <span id="person-account-email" class="text-sm">{account_text(@row.account)}</span>
                <button
                  id="person-account-unlink"
                  type="button"
                  class="btn btn-ghost btn-xs"
                  phx-click="org_unlink_account"
                  data-confirm={"Unlink #{account_text(@row.account)} from #{@row.principal.display_name}? Their sign-in stops showing their own usage."}
                >
                  Unlink
                </button>
              </fieldset>
            <% @free_accounts == [] -> %>
              <p class="mt-1 text-sm text-muted">
                — No unlinked sign-in accounts. Invite someone on Access › Accounts &amp; Roles.
              </p>
            <% true -> %>
              <p class="mt-1 text-sm text-muted">
                Link the account this person signs in with, so their Personal overview shows them their own spend.
              </p>
              <.form
                for={%{}}
                as={:account}
                id="person-account-form"
                phx-submit="org_link_account"
                class="mt-2"
              >
                <fieldset disabled={!@can_manage} class="flex flex-wrap items-end gap-2">
                  <div class="min-w-0 grow">
                    <Controls.field_picker
                      id="person-account-user"
                      name="account[user_id]"
                      label="Account"
                      prompt="Choose an account"
                      options={@free_accounts}
                    />
                  </div>
                  <button id="person-account-link" class="btn btn-sm mb-2">Link</button>
                </fieldset>
              </.form>
          <% end %>
        </section>

        <section id="person-identities" class="border-t border-base-300 pt-4">
          <h4 class="text-sm font-medium">Linked Identities</h4>
          <p class="mt-1 text-sm text-muted">
            What this person's traffic carries. Requests with any of these count as theirs.
          </p>
          <p :if={@row.identities == []} class="mt-2 text-sm text-muted">—</p>
          <fieldset :if={@row.identities != []} disabled={!@can_manage} class="mt-2 overflow-x-auto">
            <%!-- sort: none — a person has a handful, in kind order --%>
            <%!-- drill: none — identities of the person being edited; Unlink acts in place --%>
            <table id="person-identities-table" class="table table-sm">
              <tbody>
                <tr :for={identity <- @row.identities} id={"identity-#{identity.id}"}>
                  <td class="whitespace-nowrap">{OrgDirectory.identity_kind(identity.kind)}</td>
                  <td class="font-mono text-xs">
                    <span class="block max-w-28 truncate sm:max-w-48" title={identity.value}>
                      {identity.value}
                    </span>
                  </td>
                  <td class="hidden text-xs text-muted sm:table-cell">
                    {OrgDirectory.source(identity.source)}
                  </td>
                  <td class="text-right">
                    <button
                      id={"identity-#{identity.id}-unlink"}
                      type="button"
                      class="btn btn-ghost btn-xs"
                      phx-click="org_release_identity"
                      phx-value-id={identity.id}
                      data-confirm="Unlink this identity? Its requests from now on stop counting as this person's."
                    >
                      Unlink
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </fieldset>
          <button
            :if={!@dialog[:identity_form]}
            id="person-identity-add"
            type="button"
            class="btn btn-ghost btn-sm mt-2"
            phx-click="org_identity_form"
            disabled={!@can_manage}
          >
            <.icon name="hero-plus" class="size-4" /> Link an identity
          </button>
          <.form
            :if={@dialog[:identity_form]}
            for={%{}}
            as={:identity}
            id="identity-form"
            phx-submit="org_link_identity"
            class="mt-2"
          >
            <fieldset disabled={!@can_manage}>
              <div class="grid gap-2 sm:grid-cols-[minmax(0,1fr)_minmax(0,1.5fr)_auto] sm:items-end">
                <Controls.field_picker
                  id="identity-kind"
                  name="identity[kind]"
                  value="asserted_user"
                  label="Kind"
                  options={
                    Enum.map(OrgDirectory.identity_kinds(), fn {value, word} -> {word, value} end)
                  }
                />
                <label class="ix-field mb-2" for="identity-value">
                  <span class="label ix-label mb-1">Value</span>
                  <input
                    id="identity-value"
                    type="text"
                    name="identity[value]"
                    required
                    autocomplete="off"
                    spellcheck="false"
                    class="input input-sm w-full font-mono"
                  />
                </label>
                <button id="identity-link" class="btn btn-sm mb-2">Link</button>
              </div>
            </fieldset>
          </.form>
        </section>
      </section>
    </.editor_surface>
    """
  end

  defp account_title(email) when is_binary(email), do: email
  defp account_title(_account), do: nil

  defp account_text(nil), do: "—"
  defp account_text(:hidden), do: "Linked"
  defp account_text(email), do: email

  defp unit_options(page) do
    for row <- page.units, row.unit.status == "active", do: {row.label, row.unit.id}
  end

  defp move_text(nil, _new, _labels), do: nil

  defp move_text(%{unit: old}, new, labels) do
    old_id = old && old.id
    new = if new in [nil, ""], do: nil, else: new

    cond do
      old_id == new ->
        nil

      is_nil(old_id) ->
        "Places them in #{labels[new]} from today."

      is_nil(new) ->
        "Takes them out of #{labels[old_id]} from today; history stays with #{labels[old_id]}."

      true ->
        "Moves them from #{labels[old_id]} to #{labels[new]} from today; history stays with #{labels[old_id]}."
    end
  end

  defp filtered(rows, filter) do
    q = filter["q"] |> to_string() |> String.trim() |> String.downcase()

    units = IxwayWeb.TableFilters.values(filter["unit"])
    kinds = IxwayWeb.TableFilters.values(filter["kind"])

    Enum.filter(rows, fn row ->
      (filter["retired"] == "true" or row.principal.status == "active") and
        (units == [] or if(row.unit, do: row.unit.id, else: "none") in units) and
        (kinds == [] or row.principal.kind in kinds) and
        (q == "" or text_match?(row, q))
    end)
  end

  # Names and units read A to Z; spend reads biggest first, unpriced and
  # absent spend last either way.
  defp sorted(rows, {field, direction}) do
    {present, absent} = Enum.split_with(rows, &(not is_nil(sort_key(&1, field))))
    Enum.sort_by(present, &sort_key(&1, field), sorter(field, direction)) ++ absent
  end

  defp sort_key(row, :name), do: String.downcase(row.principal.display_name)
  defp sort_key(row, :unit), do: row.unit_label && String.downcase(row.unit_label)
  defp sort_key(%{totals: %{cost_usd: %Decimal{} = cost}}, :spend), do: cost
  defp sort_key(_row, :spend), do: nil

  defp sorter(:spend, direction), do: {direction, Decimal}
  defp sorter(_field, direction), do: direction

  defp text_match?(row, q) do
    [
      row.principal.display_name,
      row.principal.external_ref,
      is_binary(row.account) && row.account
    ]
    |> Enum.concat(Enum.map(row.identities, & &1.value))
    |> Enum.any?(&(is_binary(&1) and String.contains?(String.downcase(&1), q)))
  end

  ## Commands

  @doc "Handles directory filters and edits to people, memberships and linked identities."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("org_filter_people", %{"filter" => params}, socket) do
    filter = Map.merge(default_filter(), Map.take(params, Map.keys(default_filter())))
    {:noreply, OrganizationArea.update_ui(socket, &%{&1 | people_filter: filter})}
  end

  def handle_event("org_sort_people", %{"field" => field}, socket)
      when field in ~w(name unit spend) do
    field = String.to_existing_atom(field)

    {:noreply,
     OrganizationArea.update_ui(socket, fn ui ->
       sort =
         case ui.people_sort do
           {^field, :asc} -> {field, :desc}
           {^field, :desc} -> {field, :asc}
           _other -> {field, if(field == :spend, do: :desc, else: :asc)}
         end

       %{ui | people_sort: sort}
     end)}
  end

  def handle_event("org_sort_people", _params, socket), do: {:noreply, socket}

  def handle_event("org_new_person", _params, socket) do
    unit =
      case IxwayWeb.TableFilters.values(socket.assigns.org_ui.people_filter["unit"]) do
        [id] when id != "none" -> id
        _ -> ""
      end

    draft = %{"kind" => "human", "org_unit_id" => unit}

    {:noreply,
     OrganizationArea.open_dialog(socket, %{kind: :person, id: nil, focus: :all}, draft)}
  end

  def handle_event("org_edit_person", %{"id" => id}, socket), do: edit(socket, id, :all)
  def handle_event("org_change_unit", %{"id" => id}, socket), do: edit(socket, id, :unit)

  def handle_event("org_draft_person", %{"person" => params}, socket) do
    {:noreply, OrganizationArea.update_ui(socket, &%{&1 | draft: Map.merge(&1.draft, params)})}
  end

  def handle_event("org_identity_form", _params, socket) do
    {:noreply,
     OrganizationArea.update_ui(socket, fn
       %{dialog: %{kind: :person} = dialog} = ui ->
         %{ui | dialog: Map.put(dialog, :identity_form, true)}

       ui ->
         ui
     end)}
  end

  def handle_event("org_save_person", %{"person" => params}, socket) do
    socket = OrganizationArea.update_ui(socket, &%{&1 | draft: Map.merge(&1.draft, params)})
    scope = socket.assigns.current_scope

    case socket.assigns.org_ui.dialog do
      %{kind: :person, id: nil} ->
        result = Repo.transaction(fn -> create_person(scope, params) end)
        OrganizationArea.written(socket, result, "Added #{params["display_name"]}")

      %{kind: :person, id: id} ->
        row = Enum.find(socket.assigns.org_page.people, &(&1.principal.id == id))
        result = Repo.transaction(fn -> update_person(scope, id, row, params) end)
        OrganizationArea.written(socket, result, "Saved #{row && row.principal.display_name}")

      _no_dialog ->
        {:noreply, socket}
    end
  end

  def handle_event("org_retire_person", %{"id" => id}, socket) do
    result = Org.update_principal(socket.assigns.current_scope, id, %{status: "retired"})
    OrganizationArea.written(socket, result, "Retired #{name(result)}")
  end

  def handle_event("org_reactivate_person", %{"id" => id}, socket) do
    result = Org.update_principal(socket.assigns.current_scope, id, %{status: "active"})
    OrganizationArea.written(socket, result, "Reactivated #{name(result)}")
  end

  def handle_event("org_link_account", %{"account" => %{"user_id" => user_id}}, socket) do
    with_person(socket, fn id ->
      result =
        if user_id in [nil, ""],
          do: {:error, "Choose an account to link."},
          else: Org.link_account(socket.assigns.current_scope, id, user_id)

      OrganizationArea.written(socket, result, "Linked the sign-in account", keep_open: true)
    end)
  end

  def handle_event("org_unlink_account", _params, socket) do
    with_person(socket, fn id ->
      result = Org.unlink_account(socket.assigns.current_scope, id)
      OrganizationArea.written(socket, result, "Unlinked the sign-in account", keep_open: true)
    end)
  end

  def handle_event("org_link_identity", %{"identity" => params}, socket) do
    with_person(socket, fn id ->
      attrs = %{
        "principal_id" => id,
        "kind" => params["kind"],
        "value" => String.trim(params["value"] || ""),
        "source" => "manual"
      }

      case Org.claim_identity(socket.assigns.current_scope, attrs) do
        {:ok, _} = ok ->
          socket =
            OrganizationArea.update_ui(
              socket,
              &%{&1 | dialog: Map.delete(&1.dialog, :identity_form)}
            )

          OrganizationArea.written(socket, ok, "Linked #{attrs["value"]}", keep_open: true)

        refused ->
          OrganizationArea.written(socket, refused, "")
      end
    end)
  end

  def handle_event("org_release_identity", %{"id" => id}, socket) do
    result = Org.release_identity(socket.assigns.current_scope, id, DateTime.utc_now())
    keep_open = match?(%{kind: :person}, socket.assigns.org_ui.dialog)
    OrganizationArea.written(socket, result, "Unlinked the identity", keep_open: keep_open)
  end

  defp edit(socket, id, focus) do
    case Enum.find(socket.assigns.org_page.people, &(&1.principal.id == id)) do
      nil ->
        {:noreply, socket}

      %{principal: principal, unit: unit} ->
        draft = %{
          "display_name" => principal.display_name,
          "kind" => principal.kind,
          "external_ref" => principal.external_ref,
          "org_unit_id" => (unit && unit.id) || ""
        }

        {:noreply,
         OrganizationArea.open_dialog(socket, %{kind: :person, id: id, focus: focus}, draft)}
    end
  end

  # The dialog names the person, never the event: a forged id is not trusted.
  defp with_person(socket, fun) do
    case socket.assigns.org_ui.dialog do
      %{kind: :person, id: id} when is_binary(id) -> fun.(id)
      _no_person -> {:noreply, put_flash(socket, :error, "Open a person first.")}
    end
  end

  defp create_person(scope, params) do
    with {:ok, principal} <- Org.create_principal(scope, details(params)),
         :ok <- place(scope, principal.id, nil, params["org_unit_id"]),
         :ok <- link(scope, principal, params["user_id"]) do
      principal
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp update_person(_scope, _id, nil, _params), do: Repo.rollback(:not_found)

  defp update_person(scope, id, row, params) do
    details = details(params)

    with {:ok, principal} <-
           if(details == %{},
             do: {:ok, row.principal},
             else: Org.update_principal(scope, id, details)
           ),
         :ok <- place(scope, id, row.unit, params["org_unit_id"]) do
      principal
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp details(params) do
    params
    |> Map.take(~w(display_name kind external_ref))
    |> Map.new(fn
      {"external_ref", ref} -> {"external_ref", blank(ref)}
      pair -> pair
    end)
  end

  defp blank(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp blank(value), do: value

  # A unit change is a move from now: `create_membership/2` closes the
  # membership in force, so history stays with the old unit. "No unit" ends it.
  defp place(_scope, _id, _current, nil), do: :ok

  defp place(scope, id, current, new) do
    current_id = current && current.id
    new = blank(new)

    cond do
      new == current_id -> :ok
      is_nil(new) -> end_placement(scope, id)
      true -> ok(Org.create_membership(scope, %{"principal_id" => id, "org_unit_id" => new}))
    end
  end

  defp end_placement(scope, id) do
    now = DateTime.utc_now()

    # The membership ids are read as the page reads the directory; ending
    # one is the checked write.
    id
    |> Org.list_memberships()
    |> Enum.filter(&(&1.primary and is_nil(&1.valid_until)))
    |> Enum.reduce_while(:ok, fn membership, :ok ->
      case Org.end_membership(scope, membership.id, now) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp link(_scope, _principal, user_id) when user_id in [nil, ""], do: :ok
  defp link(scope, principal, user_id), do: ok(Org.link_account(scope, principal.id, user_id))

  defp ok({:ok, _}), do: :ok
  defp ok({:error, _} = error), do: error

  defp name({:ok, principal}), do: principal.display_name
  defp name(_refused), do: ""
end
