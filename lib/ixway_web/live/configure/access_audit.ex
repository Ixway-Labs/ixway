defmodule IxwayWeb.Configure.AccessAudit do
  @moduledoc """
  Access › Audit log: the recorded security actions and decisions
  (`Ixway.Access.AuditLog`), rendered and answered inside
  `IxwayWeb.AccessLive`.

  ## Reading it

  The table names each row in words: who acted, what they did (the
  catalogued label, `Ixway.Access.AuditCatalogue`, over the raw code), on
  what, and how it ended, as a word badge. A row's click opens its detail
  dialog: every field, the related setting and credential changes with a
  setting's before and after, and the row's metadata. Its ⋯ menu narrows the
  log to the row's actor, target or correlation.

  ## Filters

  Search, action, actor, result, target type and a time range apply as they
  change; ids sit under "More filters". Every filter, and the open entry,
  lives in the URL (`?tab=audit&…&entry=`), so a filtered view or one entry
  is a link and Back undoes a change. Active filters show as removable
  chips, and the export link exports the filtered set.

  ## Who reads it

  An owner or a security administrator (`visible?/1`,
  `Ixway.Access.org_access_manager?/1`). Every event checks that again
  before it loads anything, and `Ixway.Access.AuditLog` checks it once more
  on every read, so a forged event from anyone else reads nothing.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2, stream: 4]

  alias Ixway.Access
  alias Ixway.Access.{AuditCatalogue, AuditLog}
  alias Ixway.Operator.Settings
  alias IxwayWeb.TimeText
  alias Plug.Conn.Query

  @events ~w(audit_filter audit_more audit_show audit_drop audit_clear)
  @page 25
  @filters ~w(q action actor_id actor_role result target_type range from to resource_id correlation_id)
  @checkboxes ~w(action actor_id actor_role result target_type)
  # The row menu's "Show …" items: the filters a row can set.
  @row_filters ~w(actor_id resource_id correlation_id)

  # Atoms are made at compile time from the fixed filter names, never from params.
  @filter_atoms Map.new(@filters, &{&1, String.to_atom(&1)})
  @ranges [
    {"Last 24 hours", "24h"},
    {"Last 7 days", "7d"},
    {"Last 30 days", "30d"},
    {"Custom range", "custom"}
  ]
  @results [
    {"Allowed", "allowed"},
    {"Authorized", "authorized"},
    {"Committed", "transaction_committed"},
    {"Denied", "denied"},
    {"Failed", "failed"}
  ]

  @doc "The events this tab answers."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "Whether `scope` may read the audit log."
  @spec visible?(scope :: term()) :: boolean()
  def visible?(scope), do: Access.org_access_manager?(scope)

  @doc "The assigns the tab reads, set once on mount; entries load when it opens."
  @spec init(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    socket
    |> assign(
      audit_filters: %{},
      audit_loaded: nil,
      audit_entry: nil,
      audit_next: nil,
      audit_count: 0,
      audit_accounts: nil
    )
    |> stream(:audit, [], dom_id: &"access-audit-#{&1.id}")
  end

  @doc """
  Opens the tab from the URL: reads its filters and reloads the list when
  they changed, then reads the entry the URL names, if any.
  """
  @spec open(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open(socket, params) do
    filters = normalize(params)
    socket = assign(socket, :audit_filters, filters)

    socket =
      if socket.assigns.audit_loaded == filters,
        do: socket,
        else: socket |> load(nil) |> assign(:audit_loaded, filters)

    socket
    |> assign_accounts()
    |> assign(:audit_entry, entry(socket.assigns.current_scope, params["entry"]))
  end

  @doc "The reader left the tab: its rows left the page, so `open/2` reads them again."
  @spec leave(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def leave(socket), do: assign(socket, audit_loaded: nil, audit_entry: nil)

  @doc "Answers one of `events/0`, for an audit reader only."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event(event, params, socket) do
    if visible?(socket.assigns.current_scope) do
      {:noreply, answer(event, params, socket)}
    else
      {:noreply, put_flash(socket, :error, "The audit log is outside your permissions.")}
    end
  end

  defp answer("audit_filter", %{"audit" => params}, socket) when is_map(params),
    do: patch(socket, normalize(params))

  defp answer("audit_more", _params, %{assigns: %{tab: "audit", audit_next: next}} = socket)
       when not is_nil(next),
       do: load(socket, next)

  defp answer("audit_show", %{"filter" => key, "value" => value}, socket)
       when key in @row_filters and is_binary(value),
       do: patch(socket, normalize(Map.put(socket.assigns.audit_filters, key, value)))

  defp answer("audit_drop", %{"filter" => key}, socket) when key in @filters do
    dropped = if key == "range", do: ~w(range from to), else: [key]
    patch(socket, Map.drop(socket.assigns.audit_filters, dropped))
  end

  defp answer("audit_clear", _params, socket), do: patch(socket, %{})
  defp answer(_event, _params, socket), do: socket

  defp patch(socket, filters), do: push_patch(socket, to: audit_path(filters))

  @doc "The tab's address for `filters`, with `entry` open when given."
  @spec audit_path(filters :: map(), entry :: String.t() | nil) :: String.t()
  def audit_path(filters, entry \\ nil) do
    query =
      [{"tab", "audit"} | Enum.sort(filters)] ++ if(entry, do: [{"entry", entry}], else: [])

    "/configure/access?" <> Query.encode(query)
  end

  # Only the known filters, each a short non-empty string. A preset range
  # drops the custom dates; dates without a range read as a custom one.
  defp normalize(params) do
    filters =
      for key <- @filters,
          value = params[key],
          is_binary(value),
          value = String.trim(value),
          byte_size(value) in 1..128,
          into: %{},
          do: {key, value}

    filters = Map.merge(filters, IxwayWeb.TableFilters.normalize(params, @checkboxes))

    case filters do
      %{"range" => "custom"} ->
        filters

      %{"range" => range} when range in ["24h", "7d", "30d"] ->
        Map.drop(filters, ~w(from to))

      %{"range" => _unknown} ->
        Map.drop(filters, ~w(range from to))

      _none when is_map_key(filters, "from") or is_map_key(filters, "to") ->
        Map.put(filters, "range", "custom")

      _none ->
        filters
    end
  end

  defp options(filters) do
    filters
    |> Map.delete("range")
    |> Map.merge(range_option(filters))
    |> Enum.map(fn {key, value} -> {Map.fetch!(@filter_atoms, key), value} end)
  end

  defp range_option(%{"range" => "custom"}), do: %{}
  defp range_option(%{"range" => range}), do: %{"range" => range}
  defp range_option(_filters), do: %{}

  defp load(socket, cursor) do
    opts =
      options(socket.assigns.audit_filters) ++
        [limit: @page] ++ if(cursor, do: [after: cursor], else: [])

    case Access.audit_log(socket.assigns.current_scope, opts) do
      {:ok, %{entries: entries, next: next}} ->
        socket
        |> stream(:audit, entries, reset: is_nil(cursor))
        |> assign(:audit_next, next)
        |> assign(
          :audit_count,
          if(cursor, do: socket.assigns.audit_count, else: 0) + length(entries)
        )

      _refused ->
        socket
        |> assign(audit_next: nil, audit_count: 0, tab: "accounts")
        |> put_flash(:error, "The audit log is outside your permissions.")
    end
  end

  defp assign_accounts(%{assigns: %{audit_accounts: nil}} = socket) do
    case AuditLog.accounts(socket.assigns.current_scope) do
      {:ok, accounts} -> assign(socket, :audit_accounts, accounts)
      _refused -> socket
    end
  end

  defp assign_accounts(socket), do: socket

  defp entry(scope, id) when is_binary(id) do
    case Access.audit_log(scope, id: id, limit: 1) do
      {:ok, %{entries: [entry]}} -> entry
      _none -> nil
    end
  end

  defp entry(_scope, _id), do: nil

  attr :streams, :any, required: true
  attr :filters, :map, required: true
  attr :entry, :map, default: nil
  attr :count, :integer, required: true
  attr :next, :any, default: nil
  attr :accounts, :list, default: nil
  attr :scope, :any, required: true

  @doc "The Audit log tab: filters, chips, the table, its pager and the detail dialog."
  @spec tab(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tab(assigns) do
    assigns =
      assign(assigns,
        accounts: assigns.accounts || [],
        chips: chips(assigns.filters, assigns.accounts || []),
        export?: Access.allowed?(assigns.scope, :export_aggregate)
      )

    ~H"""
    <.panel id="access-audit-panel" aria-labelledby="access-tab-audit">
      <div class="flex items-center gap-2 px-4 pt-3 text-sm text-muted">
        Newest first
        <.info label="About the audit log">
          Recorded security actions and decisions. Authorized means permission was granted; Committed confirms the enclosing transaction. Legacy entries retain their original meanings.
        </.info>

        <.link
          :if={@export?}
          id="audit-export"
          href={"/configure/access/audit.json?" <> Query.encode(Enum.sort(@filters))}
          class="btn btn-ghost btn-sm ml-auto"
          title="The newest 200 entries matching these filters, as JSON. The file links to the next 200."
        >Export JSON</.link>
      </div>

      <.filters filters={@filters} accounts={@accounts} />

      <div
        :if={@chips != []}
        id="audit-chips"
        class="flex flex-wrap items-center gap-2 border-t border-base-300 px-4 py-3"
      >
        <span :for={chip <- @chips} id={"audit-chip-#{chip.key}"} class="ix-chip badge badge-sm">
          <.icon name="hero-funnel" class="size-3" />
          <span class="text-muted">{chip.name}:</span>
          <span class={chip.mono && "font-mono"}>{chip.value}</span>
          <button
            id={"audit-chip-#{chip.key}-remove"}
            type="button"
            phx-click="audit_drop"
            phx-value-filter={chip.key}
            aria-label={"Remove #{chip.name} filter"}
            class="ix-chip-x ml-0.5 cursor-pointer hover:text-error"
          >
            ✕
          </button>
        </span>
        <button id="audit-clear" type="button" class="btn btn-ghost btn-xs" phx-click="audit_clear">
          Clear filters
        </button>
      </div>

      <div
        :if={@count > 0}
        id="access-audit-entries"
        tabindex="0"
        role="region"
        aria-label="Audit entries"
        class="ix-scroll-x min-w-0 max-w-full overflow-x-auto border-t border-base-300"
      >
        <%!-- sort: none — the log reads newest first and pages by a cursor on that order --%>
        <table class="table table-sm min-w-[46rem]">
          <thead>
            <tr>
              <th scope="col">{IxwayWeb.Terms.measure(:time)}</th>
              <th scope="col">Actor</th>
              <th scope="col">Action</th>
              <th scope="col">Target</th>
              <th scope="col">Result</th>
              <th scope="col"><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody id="access-audit-log" phx-update="stream">
            <tr
              :for={{dom_id, entry} <- @streams.audit}
              id={dom_id}
              class="hover:cursor-pointer hover:bg-base-200"
            >
              <td class="whitespace-nowrap text-sm"><.ago_time at={entry.at} /></td>
              <td><.actor entry={entry} /></td>
              <td>
                <.link
                  id={"audit-#{entry.id}-open"}
                  patch={audit_path(@filters, entry.id)}
                  data-row-link
                  class="block text-sm font-medium"
                >
                  {AuditCatalogue.label(entry.action)}
                </.link>
                <span class="block font-mono text-xs text-muted wrap-anywhere">{entry.action}</span>
              </td>
              <td><.target target={entry.target} /></td>
              <td><.result id={"audit-#{entry.id}-result"} result={entry.result} /></td>
              <td class="w-0 text-right">
                <.row_menu entry={entry} filters={@filters} />
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <div :if={@count == 0} id="access-audit-empty" class="border-t border-base-300">
        <.empty_state
          reason={if(@filters == %{}, do: :none_yet, else: :filtered)}
          clear_event={nil}
          title={if(@filters == %{}, do: "No audit entries", else: "No entries match these filters")}
        />
      </div>
      <div :if={@next} class="border-t border-base-300 p-3">
        <.button
          id="access-audit-more"
          type="button"
          class="btn btn-ghost btn-sm"
          phx-click="audit_more"
        >
          Older entries
        </.button>
      </div>
    </.panel>

    <.detail :if={@entry} entry={@entry} filters={@filters} />
    """
  end

  attr :filters, :map, required: true
  attr :accounts, :list, required: true

  defp filters(assigns) do
    assigns =
      assign(assigns,
        action_options: action_options(assigns.filters["action"]),
        actor_options: actor_options(assigns.accounts, assigns.filters["actor_id"]),
        target_options: AuditCatalogue.target_types(),
        results: @results,
        ranges: @ranges,
        more?:
          Map.has_key?(assigns.filters, "resource_id") or
            Map.has_key?(assigns.filters, "correlation_id")
      )

    ~H"""
    <.form
      for={to_form(@filters, as: :audit)}
      id="audit-filters"
      phx-change="audit_filter"
      phx-submit="audit_filter"
      class="space-y-3 p-4"
    >
      <.input
        name="audit[q]"
        id="audit-q"
        type="search"
        value={@filters["q"]}
        label="Search"
        placeholder="Action, email, key, project or unit"
        phx-debounce="300"
      />
      <div class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3 2xl:grid-cols-6">
        <Controls.field_picker
          id="audit-action"
          name="audit[action]"
          multiple
          label="Action"
          value={@filters["action"] || ""}
          options={@action_options}
        />
        <Controls.field_picker
          id="audit-actor"
          name="audit[actor_id]"
          multiple
          label="Actor"
          value={@filters["actor_id"] || ""}
          options={@actor_options}
        />
        <Controls.field_picker
          id="audit-role"
          name="audit[actor_role]"
          multiple
          label="Actor’s current role"
          value={@filters["actor_role"] || ""}
          options={[
            {"Any role", ""} | Enum.map(Access.roles(), &{IxwayWeb.RoleMatrix.role_label(&1), &1})
          ]}
        />
        <Controls.field_picker
          id="audit-result"
          name="audit[result]"
          multiple
          label="Result"
          value={@filters["result"] || ""}
          options={[{"Any result", ""} | @results]}
        />
        <Controls.field_picker
          id="audit-target-type"
          name="audit[target_type]"
          multiple
          label="Target type"
          value={@filters["target_type"] || ""}
          options={[{"Any target", ""} | @target_options]}
        />
        <Controls.field_picker
          id="audit-range"
          name="audit[range]"
          label="Time"
          value={@filters["range"] || ""}
          options={[{"Any time", ""} | @ranges]}
        />
      </div>
      <div
        :if={@filters["range"] == "custom"}
        id="audit-custom-range"
        class="grid gap-3 sm:grid-cols-2"
      >
        <.input
          name="audit[from]"
          id="audit-from"
          type="date"
          value={@filters["from"]}
          label="From (UTC)"
        />
        <.input
          name="audit[to]"
          id="audit-to"
          type="date"
          value={@filters["to"]}
          label="Through (UTC)"
        />
      </div>
      <details id="audit-more-filters" open={@more?}>
        <summary class="cursor-pointer text-sm font-medium">More filters</summary>
        <div class="mt-3 grid gap-3 sm:grid-cols-2">
          <.input
            name="audit[resource_id]"
            id="audit-resource"
            value={@filters["resource_id"]}
            label="Target ID"
            class="input input-sm w-full font-mono"
            phx-debounce="300"
          />
          <.input
            name="audit[correlation_id]"
            id="audit-correlation"
            value={@filters["correlation_id"]}
            label="Correlation ID"
            class="input input-sm w-full font-mono"
            phx-debounce="300"
          />
        </div>
      </details>
    </.form>
    """
  end

  # The catalogue's actions in their groups, after "Any action". A code
  # arriving by link that the catalogue does not know is offered as itself.
  defp action_options(current) do
    other = for code <- List.wrap(current), !AuditCatalogue.known?(code), do: {code, code}
    groups = if other == [], do: [], else: [{"Other", other}]
    [{"Any action", ""} | AuditCatalogue.groups() ++ groups]
  end

  defp actor_options(accounts, current) do
    other = for id <- List.wrap(current), !List.keymember?(accounts, id, 1), do: {id, id}
    [{"Anyone", ""} | accounts ++ other]
  end

  defp chips(filters, accounts) do
    for key <- @filters,
        value = filters[key],
        chip = chip(key, value, filters, accounts),
        do: chip
  end

  defp chip(key, values, filters, accounts) when is_list(values) do
    [first | _] = chips = Enum.map(values, &chip(key, &1, filters, accounts))
    %{first | value: Enum.map_join(chips, ", ", & &1.value)}
  end

  defp chip("q", value, _filters, _accounts), do: chip_of("q", "Search", "“#{value}”")
  defp chip("action", value, _f, _a), do: chip_of("action", "Action", AuditCatalogue.label(value))

  defp chip("actor_id", value, _filters, accounts) do
    case List.keyfind(accounts, value, 1) do
      {email, _id} -> chip_of("actor_id", "Actor", email)
      nil -> chip_of("actor_id", "Actor", value, true)
    end
  end

  defp chip("actor_role", value, _f, _a),
    do: chip_of("actor_role", "Current role", IxwayWeb.RoleMatrix.role_label(value))

  defp chip("result", value, _f, _a), do: chip_of("result", "Result", result_label(value))

  defp chip("target_type", value, _filters, _accounts) do
    label =
      Enum.find_value(AuditCatalogue.target_types(), value, fn {label, slug} ->
        slug == value && label
      end)

    chip_of("target_type", "Target", label)
  end

  defp chip("range", "custom", filters, _accounts),
    do: chip_of("range", "Time", "#{filters["from"] || "…"} – #{filters["to"] || "…"} UTC")

  defp chip("range", value, _filters, _accounts) do
    chip_of("range", "Time", Enum.find_value(@ranges, value, fn {l, v} -> v == value && l end))
  end

  defp chip("resource_id", value, _f, _a), do: chip_of("resource_id", "Target ID", value, true)

  defp chip("correlation_id", value, _f, _a),
    do: chip_of("correlation_id", "Correlation", value, true)

  # The dates belong to the range's chip.
  defp chip(_key, _value, _filters, _accounts), do: nil

  defp chip_of(key, name, value, mono \\ false),
    do: %{key: key, name: name, value: value, mono: mono}

  attr :at, :any, required: true

  defp ago_time(assigns) do
    assigns = assign(assigns, ago: ago(assigns.at), full: TimeText.format(assigns.at, :second))

    ~H"""
    <time :if={@at} datetime={DateTime.to_iso8601(@at)} title={@full}>{@ago}</time>
    <span :if={!@at}>—</span>
    """
  end

  defp ago(at), do: TimeText.ago(at, DateTime.utc_now())

  attr :entry, :map, required: true

  defp actor(assigns) do
    {name, type} = actor_text(assigns.entry.actor)
    assigns = assign(assigns, name: name, type: type)

    ~H"""
    <span
      id={"audit-#{@entry.id}-actor-name"}
      class="block max-w-36 truncate text-sm"
      title={@name}
    >{@name}</span>
    <span :if={@type} id={"audit-#{@entry.id}-actor-type"} class="block text-xs text-muted">
      {@type}
    </span>
    """
  end

  defp actor_text(%{email: email}) when is_binary(email), do: {email, nil}
  defp actor_text(%{type: "system"}), do: {"Deployment operator", "System"}
  defp actor_text(%{type: "detection"}), do: {"Efficiency detection", "Ixway"}
  defp actor_text(%{type: "deployment_operator"}), do: {"Deployment operator", "System"}

  defp actor_text(%{type: "service", name: name}),
    do: {name || "Unnamed platform key", "Platform key"}

  defp actor_text(%{type: "anonymous"}), do: {"Not signed in", "Anonymous"}
  defp actor_text(%{type: "human", id: id}) when is_binary(id), do: {"Removed account", "Account"}
  defp actor_text(%{type: type}), do: {"—", type && String.capitalize(type)}

  attr :target, :map, required: true

  defp target(assigns) do
    ~H"""
    <span class="block max-w-36 truncate text-sm" title={@target.email || @target.name || @target.id}>
      <%= cond do %>
        <% @target.email || @target.name -> %>
          {@target.email || @target.name}
        <% @target.id -> %>
          <span class="font-mono text-xs">{@target.id}</span>
        <% true -> %>
          —
      <% end %>
    </span>
    <span :if={@target.type} class="block text-xs text-muted">{@target.type}</span>
    """
  end

  attr :id, :string, default: nil
  attr :result, :string, required: true

  defp result(assigns) do
    ~H"""
    <span
      id={@id}
      class={[
        "badge badge-sm ix-badge whitespace-nowrap",
        result_class(@result)
      ]}
    >{result_label(@result)}</span>
    """
  end

  defp result_class(result) when result in ~w(denied failed), do: "badge-error ix-badge-err"

  defp result_class(result) when result in ~w(allowed authorized transaction_committed),
    do: "badge-success ix-badge-ok"

  defp result_class(_result), do: "badge-neutral ix-badge-neutral"

  defp result_label(result),
    do: Enum.find_value(@results, result, fn {label, value} -> value == result && label end)

  attr :entry, :map, required: true
  attr :filters, :map, required: true

  defp row_menu(assigns) do
    ~H"""
    <Controls.row_menu
      id={"audit-#{@entry.id}-menu"}
      label={"Actions for #{AuditCatalogue.label(@entry.action)}"}
    >
      <:item
        id={"audit-#{@entry.id}-view"}
        label="View details"
        icon="hero-document-magnifying-glass"
        click={JS.patch(audit_path(@filters, @entry.id))}
      />
      <:item
        id={"audit-#{@entry.id}-actor"}
        label="Show this actor's activity"
        icon="hero-magnifying-glass"
        click="audit_show"
        values={%{filter: "actor_id", value: @entry.actor.id}}
        disabled={is_nil(@entry.actor.id)}
      />
      <:item
        id={"audit-#{@entry.id}-target"}
        label="Show activity on this target"
        icon="hero-magnifying-glass"
        click="audit_show"
        values={%{filter: "resource_id", value: @entry.target.id}}
        disabled={is_nil(@entry.target.id)}
      />
      <:item
        id={"audit-#{@entry.id}-correlation"}
        label="Show this correlation"
        icon="hero-magnifying-glass"
        click="audit_show"
        values={%{filter: "correlation_id", value: @entry.correlation_id}}
        disabled={is_nil(@entry.correlation_id)}
      />
    </Controls.row_menu>
    """
  end

  attr :entry, :map, required: true
  attr :filters, :map, required: true

  defp detail(assigns) do
    {actor, actor_type} = actor_text(assigns.entry.actor)

    assigns =
      assign(assigns,
        actor: actor,
        actor_type: actor_type,
        settings: Map.new(Settings.definitions(), &{&1.key, &1.type}),
        metadata: Enum.sort(assigns.entry.metadata)
      )

    ~H"""
    <.editor_surface
      modal
      id="audit-entry"
      title={AuditCatalogue.label(@entry.action)}
      subtitle={TimeText.format(@entry.occurred_at || @entry.at, :second)}
      cancel={JS.patch(audit_path(@filters))}
      cancel_label="Close"
    >
      <div class="space-y-6">
        <dl id="audit-entry-fields" class="grid gap-x-6 gap-y-3 text-sm sm:grid-cols-[10rem_1fr]">
          <dt class="text-muted">When</dt>
          <dd>
            {TimeText.display(@entry.occurred_at || @entry.at, :second)}
            <span class="text-muted">· {ago(@entry.at)}</span>
          </dd>
          <dt class="text-muted">Actor</dt>
          <dd>
            <span class="break-all">{@actor}</span>
            <span :if={@actor_type} class="text-muted">· {@actor_type}</span>
            <span :if={@entry.actor.id} class="block break-all font-mono text-xs text-muted">
              {@entry.actor.id}
            </span>
          </dd>
          <dt class="text-muted">Action</dt>
          <dd>
            {AuditCatalogue.label(@entry.action)}
            <span class="block font-mono text-xs text-muted">{@entry.action}</span>
          </dd>
          <dt class="text-muted">Target</dt>
          <dd>
            <span class="break-all">{@entry.target.email || @entry.target.name || "—"}</span>
            <span :if={@entry.target.type} class="text-muted">· {@entry.target.type}</span>
            <span :if={@entry.target.id} class="block break-all font-mono text-xs text-muted">
              {@entry.target.id}
            </span>
          </dd>
          <dt :if={@entry.project} class="text-muted">Project</dt>
          <dd :if={@entry.project}>{@entry.project}</dd>
          <dt :if={@entry.unit} class="text-muted">Unit</dt>
          <dd :if={@entry.unit}>{@entry.unit}</dd>
          <dt class="text-muted">Result</dt>
          <dd><.result id="audit-entry-result" result={@entry.result} /></dd>
          <dt class="text-muted">Correlation</dt>
          <dd class="break-all font-mono text-xs">{@entry.correlation_id || "—"}</dd>
          <dt class="text-muted">Event</dt>
          <dd class="break-all font-mono text-xs">{@entry.id}</dd>
          <dt class="text-muted">Recorded (UTC)</dt>
          <dd class="font-mono text-xs">{DateTime.to_iso8601(@entry.at)}</dd>
          <dt class="text-muted">Authority version</dt>
          <dd class="font-mono text-xs">{@entry.access_version || "—"}</dd>
          <dt class="text-muted">Format version</dt>
          <dd class="font-mono text-xs">{@entry.event_version}</dd>
        </dl>

        <section id="audit-entry-changes" aria-labelledby="audit-entry-changes-title">
          <h3 id="audit-entry-changes-title" class="mb-2 text-sm font-semibold">Related Changes</h3>
          <p :if={@entry.related_changes == []} class="text-sm text-muted">
            No configuration changed with this entry.
          </p>
          <ul :if={@entry.related_changes != []} class="space-y-2 text-sm">
            <li :for={change <- @entry.related_changes} id={"audit-change-#{change.id}"}>
              <span class="font-mono">{change.name}</span>
              <span class="text-muted">· {change_kind(change)}</span>
              <span :if={change[:plan_id]} class="text-muted">
                ·
                <IxwayWeb.Configure.ChangeLog.via_plan
                  id={"audit-change-#{change.id}-plan"}
                  plan_id={change.plan_id}
                />
              </span>
              <span
                :if={Map.has_key?(change, :before)}
                class="block font-mono text-xs"
              >
                {value_text(@settings[change.name], change.before)} → {value_text(
                  @settings[change.name],
                  change.after
                )}
              </span>
            </li>
          </ul>
        </section>

        <section id="audit-entry-metadata" aria-labelledby="audit-entry-metadata-title">
          <h3 id="audit-entry-metadata-title" class="mb-2 text-sm font-semibold">Metadata</h3>
          <p :if={@metadata == []} class="text-sm text-muted">None recorded.</p>
          <dl :if={@metadata != []} class="grid gap-x-6 gap-y-2 text-sm sm:grid-cols-[10rem_1fr]">
            <%= for {key, value} <- @metadata do %>
              <dt class="font-mono text-xs text-muted">{key}</dt>
              <dd class={["break-all", String.ends_with?(key, "_id") && "font-mono text-xs"]}>
                {to_string(value)}
              </dd>
            <% end %>
          </dl>
        </section>

        <div class="flex flex-wrap gap-2 border-t border-base-300 pt-4">
          <button
            :if={@entry.actor.id}
            id="audit-entry-show-actor"
            type="button"
            class="btn btn-ghost btn-sm"
            phx-click="audit_show"
            phx-value-filter="actor_id"
            phx-value-value={@entry.actor.id}
          >
            <.icon name="hero-magnifying-glass" class="size-4" /> This actor's activity
          </button>
          <button
            :if={@entry.target.id}
            id="audit-entry-show-target"
            type="button"
            class="btn btn-ghost btn-sm"
            phx-click="audit_show"
            phx-value-filter="resource_id"
            phx-value-value={@entry.target.id}
          >
            <.icon name="hero-magnifying-glass" class="size-4" /> Activity on this target
          </button>
          <button
            :if={@entry.correlation_id}
            id="audit-entry-show-correlation"
            type="button"
            class="btn btn-ghost btn-sm"
            phx-click="audit_show"
            phx-value-filter="correlation_id"
            phx-value-value={@entry.correlation_id}
          >
            <.icon name="hero-magnifying-glass" class="size-4" /> This correlation
          </button>
        </div>
      </div>
    </.editor_surface>
    """
  end

  defp change_kind(%{kind: "setting"}), do: "setting"

  defp change_kind(%{kind: "credential", change: change}) when is_binary(change),
    do: "credential #{change}"

  defp change_kind(%{kind: "configuration", subject_type: type, change: change}),
    do: "#{String.replace(type, "_", " ")} #{change}"

  defp change_kind(%{kind: kind}), do: kind

  # A stored setting value as text: a whole document is named, not shown.
  defp value_text(type, _stored) when type in [:gateway_topology, :json_object, :json_list],
    do: "document"

  defp value_text(_type, nil), do: "default"
  defp value_text(_type, %{"value" => true}), do: "on"
  defp value_text(_type, %{"value" => false}), do: "off"
  defp value_text(_type, %{"value" => nil}), do: "—"

  defp value_text(_type, %{"value" => value}) when is_binary(value) or is_number(value),
    do: to_string(value)

  defp value_text(_type, %{"value" => value}) when is_atom(value), do: to_string(value)
  defp value_text(_type, _stored), do: "document"
end
