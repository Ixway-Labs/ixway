defmodule IxwayWeb.AIBOMLive do
  @moduledoc """
  The organization's AI bill of materials: the models Ixway dispatched to
  and the services behind them, the harnesses and applications that sent
  the traffic, and the subagents, tools, MCP servers, skills, system
  prompts and network destinations it carried, each with how the bill knows
  it and what it cannot say. A tab of Organization › Observe › Agents.

  Read by `Ixway.Observe.AIBOM.report/2` from traffic already observed; the
  sections agree with the other Agents tabs under the same filter. The
  model is named for the one Ixway **dispatched** to; the ids the provider's
  responses reported are a separate fact, and its version when exactly one
  was reported (ADR-0295). Each model row says how many of its requests
  carry a provider answer, with the ids and the requests by source behind
  an (i) (`provider_reports/1`). Facts marked configured are the topology as
  it is now.

  ## Population and disclosure

  An aggregate read (`IxwayWeb.AccessPolicy`): no person appears, and the
  filter offers person and unit only to a reader who may see them
  (`IxwayWeb.Filters.assign_reader_dims/3`). The dimensions are the other
  Agents tabs' plus backend, project and harness, every one of them in
  `Ixway.Observe.AIBOM.filter_fields/0`, so each narrows every section.
  Composition also reads backend, project and harness. Tab links carry the
  filters each destination reads (`IxwayWeb.Layouts.page_tabs/1`).

  Project narrows the view and confers nothing: the page admits only
  organization-wide aggregate readers, who may already query every active
  project. Its options are the projects the reader may query
  (`Ixway.Execution.list_projects/2`, rechecked on every patch), and a
  project the address names outside them is ignored with the same chip
  whether or not it exists (`scope_projects/2`), so the filter cannot tell
  a reader about a project they cannot see. Harness is the derived
  session's, so traffic not yet derived into a session is outside every
  harness.
  System-prompt fingerprints are listed only for a reader with organization
  content access (`AccessPolicy.org_content?/1`), rechecked on every read;
  anyone else sees their count.

  ## The page's own param

  `?kind=` picks the component table's view (`IxwayWeb.AIBOMTables.views/0`)
  and is named in `page_params`, so tabs and saved views treat it as the
  page's. It is chosen with the shared picker in the component panel's
  header, not in the filter bar: it changes which rows the table shows, not
  the population the tiles count, and clearing the filter keeps it. The
  Export chooser beside the heading (`export_chooser/1`) carries the filter
  but not the view: a file is always the whole bill. It picks the file and
  whether private host names stay in it (`internal_hosts=include`); the
  page always shows them.

  The filter bar's visible controls are person, unit, project and harness,
  in that order; key, model and backend sit under Advanced filters.

  Each row's (i) beside its kind lists its facts (`row_facts/1`): what the
  catalogue, the topology, a declaration or the ledger says of it, with
  the basis of each, including a model's or backend's upstream timings and
  availability over the period. The files carry every fact; the (i) leaves
  out the few the page shows elsewhere (`IxwayWeb.AIBOMTables.page_facts/1`).
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.{Access, Execution}
  alias Ixway.Observe.AIBOM
  alias Ixway.Operator.AIBOMDeclarations
  alias Ixway.Query.Filter

  alias IxwayWeb.{
    AccessPolicy,
    AIBOMTables,
    AsyncRead,
    Configure,
    Controls,
    DurationText,
    Filters,
    ScopeLine,
    Terms,
    TimeText
  }

  alias Plug.Conn.Query

  @dims [:window, :key, :model, :backend, :project, :harness, :org_unit, :principal]
  @filter_opts [entity: :requests, default_window: :week, page_params: ["kind"]]

  # Every dimension must narrow every section of the bill: a field outside
  # `AIBOM.filter_fields/0` would raise in `Ixway.Query.Filter.Ecto`. The
  # page's test holds the list to it.
  @doc "The page's allowlist and codec options, for the tab strip, saved views, Ask and the export."
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Bill of materials")
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.org_presets())
     |> assign(:export?, false)
     |> assign(:declarations, AIBOMDeclarations.current())
     |> AsyncRead.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    slugs = project_slugs(socket)

    {:noreply,
     socket
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign_projects(slugs)
     |> then(
       &assign(
         &1,
         :filter,
         params |> Filters.parse(&1.assigns.dims, @filter_opts) |> scope_projects(Map.keys(slugs))
       )
     )
     |> assign(:view, AIBOMTables.view(params["kind"]))
     |> assign(:via, Filters.via(params))
     |> read()}
  end

  @impl true
  def handle_event(event, params, socket) do
    AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end

  defp authorized_handle_event("filter", params, socket) do
    query =
      params
      |> Filters.to_params(socket.assigns.dims, @filter_opts)
      |> with_view(socket.assigns.view)

    {:noreply, push_patch(socket, to: ~p"/agents/bill-of-materials?#{query}")}
  end

  defp authorized_handle_event("clear", _params, socket),
    do:
      {:noreply,
       push_patch(socket,
         to: ~p"/agents/bill-of-materials?#{with_view(%{}, socket.assigns.view)}"
       )}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  # The export frame loaded a page instead of saving a file: the export was
  # refused (a 403 when permission changed, a 422 for a value it cannot
  # take). The refusal's own sentence, bounded, goes to the flash, and the
  # Export control is rechecked, so a withdrawn permission also hides it.
  defp authorized_handle_event("export_failed", params, socket) do
    reason =
      case params["message"] do
        text when is_binary(text) and text != "" -> " " <> String.slice(String.trim(text), 0, 240)
        _none -> ""
      end

    {:noreply,
     socket
     |> assign(:export?, Access.allowed?(socket.assigns.current_scope, :export_aggregate))
     |> put_flash(:error, "The export was not downloaded." <> reason)}
  end

  # The kind picker in the component panel's header: a view of the table,
  # not a filter, so it patches `?kind=` and keeps the filter as it is.
  defp authorized_handle_event("kind", params, socket),
    do:
      {:noreply,
       push_patch(socket, to: view_path(socket.assigns.filter, AIBOMTables.view(params["kind"])))}

  # The projects the reader may query now, slug => name.
  defp project_slugs(socket) do
    socket.assigns.current_scope
    |> Execution.list_projects(:query_read)
    |> Map.new(&{&1.slug, &1.name})
  end

  defp assign_projects(socket, slugs) do
    assign(socket, :options, Map.put(socket.assigns.options, :project, Enum.sort(slugs)))
  end

  @doc """
  The filter with every project clause that names a project outside `slugs`
  (the projects the reader may query) moved to `invalid`, where the scope
  banner shows it as ignored. Only `eq`, `in`, `neq` and `nin` over known
  slugs stay: a partial-match or presence clause could find a project's
  traffic by a fragment of a name the reader was never shown. The chip is
  the same for a slug that exists and one that does not.
  """
  @spec scope_projects(Filter.t(), slugs :: [String.t()]) :: Filter.t()
  def scope_projects(%Filter{} = filter, slugs) do
    {kept, refused} = filter |> Filter.clauses() |> Enum.split_with(&nameable?(&1, slugs))

    case refused do
      [] ->
        filter

      refused ->
        where =
          case kept ++ Filter.compound(filter) do
            [] -> nil
            [node] -> node
            nodes -> {:and, nodes}
          end

        ignored = for {:project, _op, value} <- refused, do: ignored_project(value)
        %{filter | where: where, invalid: filter.invalid ++ ignored}
    end
  end

  defp ignored_project(value), do: %{param: "project", raw: value, reason: :invalid_value}

  defp nameable?({:project, op, value}, slugs) when op in [:eq, :neq], do: value in slugs

  defp nameable?({:project, op, values}, slugs) when op in [:in, :nin],
    do: Enum.all?(values, &(&1 in slugs))

  defp nameable?({:project, _op, _value}, _slugs), do: false
  defp nameable?(_leaf, _slugs), do: true

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  # Content access and export permission are read afresh on every load, so a
  # withdrawn grant hides fingerprints and export links at the next read.
  defp read(socket) do
    filter = socket.assigns.filter
    caller = socket.assigns.current_scope
    prompts? = AccessPolicy.org_content?(caller)

    socket
    |> assign(:export?, Access.allowed?(caller, :export_aggregate))
    |> assign(:declarations, AIBOMDeclarations.current())
    |> assign(:manage_declarations?, Configure.manageable?(caller, "data"))
    |> AsyncRead.start(fn ->
      report = AIBOM.report(filter, content?: prompts?)

      %{
        report: report,
        rows: AIBOMTables.rows(report),
        unknown_rows: AIBOMTables.unknown_rows(report),
        prompts?: prompts?
      }
    end)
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
      active={:aibom}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Bill of materials"
          scope={scope_line(@filter, @read_at, assigns[:rows])}
          ask={%{page: "Bill of materials", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About the bill of materials">
            What the organization's AI traffic used, read from observed traffic. A model is named as
            dispatched; its version is the one model id the provider reported. Configured facts are
            the current configuration, not the configuration at the time.
          </:info>
        </.page_heading>

        <div class="flex flex-wrap items-center gap-3">
          <AsyncRead.status id="aibom" loading={@loading?} label="the bill of materials" />
          <.export_chooser
            :if={@export?}
            filter={@filter}
            default_tlp={@declarations.document["default_tlp"] || AIBOMDeclarations.default_tlp()}
          />
        </div>
      </div>
      <Layouts.page_tabs active={:aibom} filter={@filter} current_scope={@current_scope} />

      <.filter_bar
        id="aibom-filters"
        primary={[:principal, :org_unit, :project, :harness]}
        controls={%{project: :select}}
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        presets={@presets}
      />

      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/agents/bill-of-materials?#{with_view(%{}, @view)}"}
        options={@options}
      />

      <AsyncRead.failed id="aibom-failed" failed={@failed} label="the bill of materials" />

      <div :if={is_nil(@read_at) and !@failed} id="aibom-skeleton" class="space-y-2" role="status">
        <span class="sr-only">Loading the bill of materials…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <div :if={@read_at && @rows == []} id="aibom-empty">
        <.empty_state reason={empty_reason(@filter)} title={empty_title(@filter, "components")} />
      </div>

      <div :if={@read_at && @rows != []} id="aibom-figures" class="space-y-6">
        <.figures
          rows={@rows}
          unknowns={@unknown_rows}
          filter={@filter}
        />

        <.about_bill
          declarations={@report.document.declarations}
          manage?={@manage_declarations?}
        />

        <.panel
          :if={@unknown_rows != []}
          id="aibom-unknowns"
          title="Limits of the bill"
          subtitle="By component · period"
        >
          <:info label="About unknowns">
            Fields a bill of materials would carry that this one leaves blank, and why. An exported
            file also lists the private host names it leaves out, as withheld from this export:
            known, and shown on this page.
          </:info>
          <.unknowns_table rows={@unknown_rows} />
        </.panel>

        <.panel
          id="aibom-components"
          title="Components"
          subtitle={"#{view_label(@view)} · period"}
        >
          <:info label="About the component table">
            Basis: how the bill knows a component, observed, configured, from the catalogue or
            inferred by a stated rule. A dash is unknown, never zero. Context tokens: definitions,
            or tokens under a skill or subagent. Billed tokens: input plus output of the traffic.
          </:info>
          <:actions>
            <.kind_picker rows={@rows} view={@view} prompts?={@prompts?} />
          </:actions>
          <div class="ix-panel-body space-y-1">
            <p id="aibom-dispatched-note" class="text-xs text-muted">
              Models are named as dispatched; versions are provider-reported. Configured facts are
              current.
            </p>
            <p
              :if={!@prompts? and @report.totals.system_prompts.distinct > 0}
              id="aibom-prompts-withheld"
              class="text-xs text-muted"
            >
              {prompts_line(@report.totals.system_prompts.distinct)}
            </p>
            <p
              :if={@report.totals.tool_definitions.unread > 0}
              id="aibom-definitions-unread"
              class="text-xs text-muted"
            >
              {unread_line(@report.totals.tool_definitions.unread)}
            </p>
            <p :if={@view == "all" and offered(@rows) > 0} id="aibom-offered-note" class="text-xs">
              <.link patch={view_path(@filter, "offered-tool")} class="link">
                {offered_line(offered(@rows))}
              </.link>
            </p>
          </div>
          <.components_table
            rows={AIBOMTables.select(@rows, @view)}
            view={@view}
            filter={@filter}
          />
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  attr :declarations, :map, required: true
  attr :manage?, :boolean, required: true

  # Who answers for the bill, what it describes and how its files are marked
  # by default, as the operator declared them (ADR-0297). Unknown is a dash.
  # The link to edit them shows only to a reader who may manage Data &
  # Privacy, where they are kept.
  defp about_bill(assigns) do
    declarations = assigns.declarations
    org = declarations.organization && declarations.organization.value
    subject = declarations.subject && declarations.subject.value

    assigns =
      assign(assigns,
        author: org && org["name"],
        subject:
          subject && Enum.join(Enum.reject([subject["name"], subject["version"]], &is_nil/1), " "),
        intended_use: subject && subject["intended_use"],
        tlp: tlp_label(declarations.default_tlp),
        tlp_declared?: declarations.default_tlp_declared?
      )

    ~H"""
    <.panel id="aibom-about" title="About this bill" subtitle="Declared by the operator">
      <:info label="About these declarations">
        What the operator states about the bill: the organization answerable for it, the system it
        describes and the sharing marking its exports carry unless the exporter chooses another.
        Ixway neither uses nor checks them.
      </:info>
      <:actions>
        <.link
          :if={@manage?}
          id="aibom-edit-declarations"
          navigate={Configure.tab_path("data", nil) <> "#bill-of-materials"}
          class="btn btn-ghost btn-sm"
        >
          Edit declarations
        </.link>
      </:actions>
      <div class="ix-panel-body">
        <.fact_list class="max-w-prose">
          <:item label="Author" hint={if @author, do: "Declared", else: "Not declared"}>
            <span id="aibom-about-author">{@author || "—"}</span>
          </:item>
          <:item label="Subject" hint={if @subject, do: "Declared", else: "Not declared"}>
            <span id="aibom-about-subject">{@subject || "—"}</span>
          </:item>
          <:item :if={@intended_use} label="Intended use" hint="Declared">
            {@intended_use}
          </:item>
          <:item
            label="Default marking"
            hint={if @tlp_declared?, do: "Declared", else: "Not declared; files default to AMBER"}
          >
            <span id="aibom-about-tlp">{@tlp}</span>
          </:item>
        </.fact_list>
      </div>
    </.panel>
    """
  end

  @tlp_labels %{
    "CLEAR" => "TLP:CLEAR",
    "GREEN" => "TLP:GREEN",
    "AMBER" => "TLP:AMBER",
    "AMBER_AND_STRICT" => "TLP:AMBER+STRICT",
    "RED" => "TLP:RED"
  }

  defp tlp_label(tlp), do: Map.get(@tlp_labels, tlp, tlp)

  attr :rows, :list, required: true
  attr :unknowns, :list, required: true
  attr :filter, :any, required: true

  defp figures(assigns) do
    # A withheld value is known; only unknowns count as fields the bill
    # cannot assert.
    unknowns = Enum.filter(assigns.unknowns, &AIBOMTables.unknown_reason?(&1.reason))

    assigns =
      assign(assigns,
        unknowns: unknowns,
        models: count(assigns.rows, :model),
        services: count(assigns.rows, :service),
        tools: Enum.count(assigns.rows, &(&1.use == :called)),
        servers: count(assigns.rows, :mcp_server),
        # The bill itself (its author and signature) is not a component.
        subjects:
          for(%{subject_id: id} <- unknowns, id != "document", uniq: true, do: id) |> length()
      )

    ~H"""
    <div class="ix-stats">
      <%!-- drill: none — the component table below is this count's list --%>
      <.stat
        id="aibom-count"
        label="Components"
        icon="hero-clipboard-document-list"
        tone={:hero}
        hint={"#{delimit(kinds(@rows))} kinds"}
      >
        <.metric_number value={length(@rows)} />
      </.stat>
      <.stat
        id="aibom-models"
        label="Models"
        icon="hero-cpu-chip"
        hint="Named as dispatched"
        href={view_path(@filter, "model")}
      >
        <.metric_number value={@models} />
      </.stat>
      <.stat
        id="aibom-services"
        label="Supplier services"
        icon="hero-server-stack"
        hint="Where models ran"
        href={view_path(@filter, "service")}
      >
        <.metric_number value={@services} />
      </.stat>
      <.stat
        id="aibom-tools"
        label="Tools called"
        icon="hero-wrench-screwdriver"
        hint={"#{delimit(@servers)} MCP servers"}
        href={view_path(@filter, "tool")}
      >
        <.metric_number value={@tools} />
      </.stat>
      <%!-- drill: none — the unknowns panel below lists them --%>
      <.stat
        id="aibom-unknown-count"
        label="Cannot assert"
        icon="hero-question-mark-circle"
        hint={"Across #{delimit(@subjects)} components"}
      >
        <.metric_number value={length(@unknowns)} />
        <:info label="About fields the bill cannot assert">
          Fields such as licence, weights, or a provider-reported model the traffic did not carry,
          which a gateway cannot show. Listed below with the reason for each.
        </:info>
      </.stat>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :view, :string, required: true
  attr :prompts?, :boolean, required: true

  # Eleven views and a list that grows with the bill: the shared searchable
  # picker (`Controls.picker`), as the choice controls card asks of more than
  # seven options, with each view's row count as the option's note. A view
  # with no rows is left out unless it is the one showing. Every kind is the
  # picker's empty choice, so its clear (×) returns to it.
  defp kind_picker(assigns) do
    counts = AIBOMTables.counts(assigns.rows)

    options =
      for {view, label} <- AIBOMTables.views(),
          view != "all",
          view == assigns.view or Map.fetch!(counts, view) > 0,
          view != "prompt" or assigns.prompts?,
          do: {label, view, delimit(Map.fetch!(counts, view))}

    assigns =
      assign(assigns,
        options: options,
        value: if(assigns.view != "all", do: assigns.view),
        placeholder: AIBOMTables.views() |> List.keyfind("all", 0) |> elem(1)
      )

    ~H"""
    <form id="aibom-kind-form" phx-change="kind" class="w-52 max-w-full">
      <label for="aibom-kind" class="sr-only">Component kind</label>
      <Controls.picker
        id="aibom-kind"
        name="kind"
        value={@value}
        options={@options}
        placeholder={@placeholder}
      />
    </form>
    """
  end

  # What the chooser offers, as the controller's `file=` values. CycloneDX
  # is the default.
  @export_files [
    {"cyclonedx", "CycloneDX 1.7 JSON"},
    {"components", "Components CSV"},
    {"unknowns", "Unknowns CSV"},
    {"relationships", "Relationships CSV"}
  ]

  attr :filter, :any, required: true
  attr :default_tlp, :string, required: true

  # One Export control beside the heading: a `<details>` menu, as the saved
  # views control is, holding a plain GET form to the export route. The
  # reader picks the file and whether private host names stay, then
  # Download submits; the controller answers with an attachment, so the
  # browser saves the file. The form targets a hidden frame: LiveView treats
  # a form submitted into the page itself as leaving it and shuts the page's
  # connection, while one aimed at a named frame leaves the page as it was.
  # The filter travels as hidden fields, exactly as `Filters.encode/2`
  # writes it into a URL; the kind the table shows does not, as a file is
  # always the whole bill. Each choice is its own fieldset, so another (a
  # sharing marking) can follow.
  defp export_chooser(assigns) do
    assigns =
      assign(assigns,
        files: @export_files,
        tlps: Enum.map(AIBOMDeclarations.tlp_values(), &{&1, tlp_label(&1)}),
        hidden:
          assigns.filter
          |> Filters.encode(@filter_opts)
          |> Query.encode()
          |> URI.query_decoder()
          |> Enum.to_list()
      )

    ~H"""
    <details
      id="aibom-export"
      class="dropdown dropdown-end"
      phx-click-away={JS.dispatch("ixway:close-menu")}
      phx-window-keydown={JS.dispatch("ixway:close-menu")}
      phx-key="Escape"
    >
      <summary id="aibom-export-open" class="btn btn-ghost btn-sm list-none gap-1">
        <.icon name="hero-arrow-down-tray" class="size-4" /> Export
      </summary>
      <form
        id="aibom-export-form"
        action={~p"/agents/bill-of-materials/export"}
        method="get"
        target="aibom-export-frame"
        aria-label="Export the whole bill"
        class="dropdown-content z-30 mt-1 w-72 max-w-[calc(100vw-2rem)] space-y-3 rounded-box border border-base-300 bg-base-100 p-3 text-sm"
      >
        <input :for={{name, value} <- @hidden} type="hidden" name={name} value={value} />
        <fieldset id="aibom-export-files" class="space-y-1.5">
          <legend class="mb-1.5 text-xs font-medium text-muted">File</legend>
          <label :for={{value, label} <- @files} class="flex cursor-pointer items-center gap-2">
            <input
              type="radio"
              id={"aibom-export-file-#{value}"}
              name="file"
              value={value}
              checked={value == "cyclonedx"}
              class="radio radio-xs"
            />
            {label}
          </label>
        </fieldset>
        <fieldset id="aibom-export-hosts-choice" class="space-y-1">
          <legend class="sr-only">Private hosts</legend>
          <label class="flex cursor-pointer items-center gap-2">
            <input
              type="checkbox"
              id="aibom-export-hosts"
              name="internal_hosts"
              value="include"
              class="checkbox checkbox-xs"
              aria-describedby="aibom-export-hosts-note"
            /> Include private host names
          </label>
          <p id="aibom-export-hosts-note" class="text-xs text-muted">
            Otherwise loopback and private hosts become a placeholder that keeps their scope.
          </p>
        </fieldset>
        <fieldset id="aibom-export-tlp-choice" class="space-y-1">
          <legend class="mb-1 text-xs font-medium text-muted">Sharing marking</legend>
          <label for="aibom-export-tlp" class="sr-only">Sharing marking</label>
          <select
            id="aibom-export-tlp"
            name="tlp"
            class="select select-sm w-full"
            aria-describedby="aibom-export-tlp-note"
          >
            <option :for={{value, label} <- @tlps} value={value} selected={value == @default_tlp}>
              {label}
            </option>
          </select>
          <p id="aibom-export-tlp-note" class="text-xs text-muted">
            Who the file may be shared with. Written into the file and its audit record.
          </p>
        </fieldset>
        <p id="aibom-export-scope" class="text-xs text-muted">
          The whole filtered bill, every kind.
        </p>
        <button id="aibom-export-download" type="submit" class="btn btn-primary btn-sm w-full">
          Download
        </button>
      </form>
      <iframe
        id="aibom-export-frame"
        name="aibom-export-frame"
        title="Bill of materials download"
        hidden
        phx-update="ignore"
        phx-hook=".ExportFrame"
      ></iframe>
      <%!-- A saved file never loads the frame; a refusal does, as the
           refusal's text. The hook reports that text so the page can say
           the export failed. --%>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ExportFrame">
        export default {
          mounted() {
            this.el.addEventListener("load", () => {
              let text = ""
              try {
                const body = this.el.contentDocument && this.el.contentDocument.body
                text = body ? body.textContent.trim() : ""
              } catch (_error) {
                text = ""
              }
              if (text !== "") this.pushEvent("export_failed", {message: text.slice(0, 240)})
            })
          }
        }
      </script>
    </details>
    """
  end

  attr :rows, :list, required: true
  attr :view, :string, required: true
  attr :filter, :any, required: true

  defp components_table(assigns) do
    ~H"""
    <div :if={@rows == []} id="aibom-view-empty">
      <.empty_state reason={:none} title="None of this kind in scope" clear_event={nil} />
    </div>
    <.live_component
      :if={@rows != []}
      module={IxwayWeb.DataTable}
      id="aibom-table"
      rows={@rows}
      row_id={&:erlang.phash2(&1.id)}
      row_drill={&drill(&1, @filter)}
    >
      <:col :let={row} label="Name" field={:name} sort={:name}>
        <span class="break-all font-medium">{row.name}</span>
      </:col>
      <%!-- The facts (i) sits with the kind: the Name cell is the row's link,
           and a button inside a link would follow it. --%>
      <:col :let={row} label="Kind" field={:kind} sort={&AIBOMTables.kind_label/1}>
        <span class="inline-flex items-center gap-1">
          {AIBOMTables.kind_label(row)} <.row_facts row={row} />
        </span>
        <span :if={declaration(row)} class="block text-xs text-muted">{declaration(row)}</span>
      </:col>
      <:col :let={row} label="Version" field={:version} sort={:version} width={280}>
        <span class="break-all">{dash(row.version)}</span>
        <.provider_reports :if={row.kind == :model} row={row} />
        <span
          :if={definitions_line(row)}
          class={[
            "block text-xs",
            drifted?(row) && "font-medium text-warning",
            !drifted?(row) && "text-muted"
          ]}
        >
          {definitions_line(row)}
        </span>
      </:col>
      <:col :let={row} label="Supplier" field={:supplier} sort={:supplier}>
        {dash(row.supplier)}
        <span :if={row.supplier_basis} class="block text-xs text-muted">
          {AIBOMTables.basis_label(row.supplier_basis)}
        </span>
      </:col>
      <:col :let={row} label="Basis" field={:basis} sort={:basis}>
        {AIBOMTables.basis_label(row.basis)}
        <span :if={confidence_line?(row)} class="block text-xs text-muted">
          {AIBOMTables.confidence_label(row.confidence)}
        </span>
      </:col>
      <:col :let={row} label="Use" field={:count} sort={:count} align="right">
        <span :if={row.use == :offered_only} class="text-muted">Offered, not called</span>
        <span :if={row.use != :offered_only} class="tabular-nums" title={use_title(row)}>
          {delimit(row.count)} {unit_label(row.unit, row.count)}
        </span>
      </:col>
      <:col
        :let={row}
        label="Context tokens"
        field={:context_tokens}
        sort={&context_tokens/1}
        align="right"
      >
        <span :if={is_nil(context_tokens(row))} class="text-base-content/30">—</span>
        <.token_count :if={context_tokens(row)} count={context_tokens(row)} />
        <span :if={context_tokens(row)} class="block text-xs text-muted">
          {context_note(row)}
        </span>
      </:col>
      <:col
        :let={row}
        label={Terms.measure(:billed_tokens)}
        field={:billed_tokens}
        sort={&billed_tokens/1}
        align="right"
      >
        <span :if={is_nil(billed_tokens(row))} class="text-base-content/30">—</span>
        <.token_count :if={billed_tokens(row)} count={billed_tokens(row)} />
      </:col>
      <:col
        :let={row}
        label={Terms.measure(:spend)}
        field={:cost_usd}
        sort={:cost_usd}
        align="right"
        width={260}
      >
        <.money
          amount={row.cost_usd}
          unpriced={unpriced_tokens_only?(row)}
          unpriced_count={unpriced_requests(row)}
        />
        <.cost_parts counters={cost_counters(row)} class="block truncate ix-money-est" />
        <span
          :if={row.unpriced_unit == :tokens and not is_nil(row.cost_usd) and (row.unpriced || 0) > 0}
          class="block text-xs text-muted"
        >
          {delimit(row.unpriced)} unpriced tokens
        </span>
      </:col>
      <:col :let={row} label="First seen" field={:first_seen} sort={:first_seen}>
        <span class="text-muted">{seen(row.first_seen)}</span>
      </:col>
      <:col :let={row} label={Terms.measure(:last_activity)} field={:last_seen} sort={:last_seen}>
        <span class="text-muted">{seen(row.last_seen)}</span>
      </:col>
    </.live_component>
    """
  end

  @doc """
  A model row's provider-report line: how many of its requests in the
  period carry a provider answer, with the provider-reported ids and their
  request counts and the requests by source behind an (i). Unknown coverage
  is a dash, never zero.
  """
  attr :row, :map, required: true

  @spec provider_reports(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def provider_reports(%{row: %{provider_reports: nil}} = assigns) do
    ~H"""
    <span class="block whitespace-nowrap text-xs text-muted">Provider-reported: —</span>
    """
  end

  def provider_reports(assigns) do
    assigns =
      assign(assigns,
        reports: assigns.row.provider_reports,
        note: version_note(assigns.row),
        pop: "aibom-reports-#{:erlang.phash2(assigns.row.id)}"
      )

    ~H"""
    <span class="flex items-center gap-1 whitespace-nowrap text-xs text-muted">
      <span class="tabular-nums">{coverage_line(@reports)}</span>
      <.info id={@pop} label={"Provider reports for #{@row.name}"} align={:end}>
        <span class="block font-medium">Provider-reported ids</span>
        <span :for={{id, count} <- @reports.ids} class="block">
          <span class="break-all font-mono">{id}</span> · {requests_phrase(count)}
        </span>
        <span :if={@reports.ids == []} class="block">None in the period</span>
        <span class="mt-2 block font-medium">Requests by source</span>
        <span :for={{source, count} <- @reports.sources} class="block">
          {AIBOMTables.source_label(source)} · {delimit(count)}
        </span>
        <span :if={@note} class="mt-2 block">Version: {@note}</span>
      </.info>
    </span>
    """
  end

  defp coverage_line(%{reported: reported, requests: requests}),
    do: "#{delimit(reported)} of #{requests_phrase(requests)} provider-reported"

  defp requests_phrase(1), do: "1 request"
  defp requests_phrase(n), do: "#{delimit(n)} requests"

  @doc """
  A row's facts behind an (i) beside its name
  (`IxwayWeb.AIBOMTables.page_facts/1`), each with how the bill knows it:
  a model's catalogue, profile and engine facts, a backend's configuration,
  a server's declaration, a tool's executors, and for a model or backend
  the upstream timings and availability the period measured. Nothing when
  a row has no fact to show.
  """
  attr :row, :map, required: true

  @spec row_facts(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def row_facts(assigns) do
    assigns =
      assign(assigns,
        facts: AIBOMTables.page_facts(assigns.row),
        pop: "aibom-facts-#{:erlang.phash2(assigns.row.id)}"
      )

    ~H"""
    <.info :if={@facts != []} id={@pop} label={"Facts for #{@row.name}"}>
      <.fact_list class="min-w-56">
        <:item :for={{key, label, fact} <- @facts} label={label} hint={fact_hint(key, fact)}>
          <span class="break-all">{fact_text(key, fact.value)}</span>
        </:item>
      </.fact_list>
    </.info>
    """
  end

  # Facts whose values are Ixway's own words, written with underscores.
  @vocabulary ~w(source_class naming origin transport reach declaration location billing_channel
                 auth_configured lifecycle scope executors declared_transports declared_auth_modes
                 endpoint_scopes stored_tiers training_use)a

  # A timing reads as the measure's statistic and DurationText; availability
  # as a rate over the requests it counts; counts grouped; lists joined; a
  # vocabulary word with its underscores spelled out.
  defp fact_text(_key, %{"p50" => p50, "p95" => p95}),
    do: "p50 #{DurationText.format(p50)} · p95 #{DurationText.format(p95)}"

  defp fact_text(:availability, rate), do: percent(rate)
  defp fact_text(_key, %DateTime{} = at), do: TimeText.display(at, :short)
  defp fact_text(_key, %Date{} = date), do: TimeText.display(date, :date)
  defp fact_text(_key, %Decimal{} = d), do: Decimal.to_string(d, :normal)

  defp fact_text(key, %{} = counts)
       when key in [:request_outcomes, :harness_sources, :vias, :executors] do
    counts
    |> Enum.sort_by(fn {name, n} -> {-n, name} end)
    |> Enum.map_join(" · ", fn {name, n} -> "#{words(name)} #{delimit(n)}" end)
  end

  # A declared organization, terms or licence: its name, then its address.
  defp fact_text(_key, %{"name" => name} = named),
    do: Enum.join([name | List.wrap(named["url"])], " · ")

  defp fact_text(:data_retention, %{"summary" => summary}), do: summary

  defp fact_text(_key, %{} = map),
    do: Enum.map_join(Enum.sort(map), " · ", fn {k, v} -> "#{words(k)} #{fact_text(nil, v)}" end)

  defp fact_text(key, list) when is_list(list),
    do: Enum.map_join(list, ", ", &fact_text(key, &1))

  defp fact_text(_key, nil), do: "—"
  # An empty string (a request that named no model) is unknown, as `nil` is.
  defp fact_text(_key, ""), do: "—"
  defp fact_text(_key, true), do: "Yes"
  defp fact_text(_key, false), do: "No"
  defp fact_text(_key, n) when is_integer(n), do: delimit(n)
  defp fact_text(key, text) when key in @vocabulary and is_binary(text), do: words(text)
  defp fact_text(_key, value), do: to_string(value)

  defp words(value), do: value |> to_string() |> String.replace("_", " ")

  # How the bill knows a fact, and for a measure what it counted. A
  # declaration says when its evidence was true and where it can be checked,
  # and whether it is over a year old or disagrees with the configuration.
  defp fact_hint(_key, %{value: %{"requests" => n}, basis: basis}),
    do: "#{basis_word(basis)} · #{requests_phrase(n)}"

  defp fact_hint(_key, %{basis: basis} = fact) do
    evidence = Map.get(fact, :evidence) || %{}

    [
      declared_when(basis, evidence[:as_of], Map.get(fact, :stale)),
      evidence[:ref],
      Map.get(fact, :conflict) && "disagrees with the configuration"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp declared_when(:declared, %Date{} = as_of, true),
    do: "Declared #{TimeText.format(as_of, :date)} (over a year ago)"

  defp declared_when(:declared, %Date{} = as_of, _fresh),
    do: "Declared #{TimeText.format(as_of, :date)}"

  defp declared_when(basis, _as_of, _stale), do: basis_word(basis)

  defp basis_word(basis),
    do: basis |> AIBOMTables.basis_label() |> to_string() |> String.downcase()

  # An MCP server declared to a provider says so under its kind.
  defp declaration(%{kind: :mcp_server, facts: %{declaration: %{value: text}}}),
    do: String.capitalize(text)

  defp declaration(_row), do: nil

  attr :rows, :list, required: true

  defp unknowns_table(assigns) do
    ~H"""
    <%!-- drill: none — each row names a field no page holds; its component is in the table above --%>
    <.live_component
      module={IxwayWeb.DataTable}
      id="aibom-unknowns-table"
      rows={@rows}
      row_id={&:erlang.phash2(&1.id)}
    >
      <:col :let={row} label="Component" field={:subject_name} sort={:subject_name}>
        <span class="break-all font-medium">{row.subject_name}</span>
        <span :if={row.subject_kind} class="block text-xs text-muted">
          {AIBOMTables.kind_label(%{kind: row.subject_kind, client_type: nil})}
        </span>
      </:col>
      <:col :let={row} label="Field" field={:field} sort={&AIBOMTables.field_label(&1.field)}>
        {AIBOMTables.field_label(row.field)}
      </:col>
      <:col :let={row} label="Reason" field={:reason} sort={&AIBOMTables.reason_label(&1.reason)}>
        <span class={!AIBOMTables.unknown_reason?(row.reason) && "font-medium"}>
          {AIBOMTables.reason_label(row.reason)}
        </span>
        <span :if={!AIBOMTables.unknown_reason?(row.reason)} class="block text-xs text-muted">
          Known, left out
        </span>
      </:col>
      <:col :let={row} label="Detail" field={:detail}>
        <span class="text-muted">{row.detail}</span>
      </:col>
    </.live_component>
    """
  end

  defp drill(row, filter), do: AIBOMTables.drill(row, filter, @filter_opts)

  defp view_path(filter, view),
    do: Filters.link(~p"/agents/bill-of-materials?#{with_view(%{}, view)}", filter, @filter_opts)

  defp with_view(query, "all"), do: query
  defp with_view(query, view), do: Map.put(query, "kind", view)

  defp view_label(view), do: AIBOMTables.views() |> List.keyfind(view, 0) |> elem(1)

  defp count(rows, kind), do: Enum.count(rows, &(&1.kind == kind))

  defp kinds(rows), do: rows |> Enum.map(& &1.kind) |> Enum.uniq() |> length()

  defp offered(rows), do: Enum.count(rows, &(&1.use == :offered_only))

  defp unread_line(1), do: "1 set of tool definitions was not read; its hashes are not listed."

  defp unread_line(n),
    do: "#{delimit(n)} sets of tool definitions were not read; their hashes are not listed."

  defp offered_line(1), do: "1 tool offered but not called →"
  defp offered_line(n), do: "#{delimit(n)} tools offered but not called →"

  defp prompts_line(1), do: "1 distinct system prompt. Listing it needs content access."

  defp prompts_line(n),
    do: "#{delimit(n)} distinct system prompts. Listing them needs content access."

  # The row's own evidence count where its kind has one: definition tokens of a
  # tool or server, tokens under a skill or subagent. Never the traffic sum.
  defp context_tokens(%{tokens: tokens}) when is_integer(tokens), do: tokens
  defp context_tokens(_row), do: nil

  defp context_note(%{kind: kind}) when kind in [:tool, :mcp_server], do: "definitions"
  defp context_note(%{kind: kind}) when kind in [:skill, :agent_type], do: "under it"
  defp context_note(_row), do: nil

  # Input plus output of the traffic a row saw, for the kinds that have no
  # count of their own. A row with a context count shows that instead.
  # Usage with no price at all (`UNPRICED`), when the reader counts tokens: a
  # token count cannot ride the request-counting `+N` badge.
  defp unpriced_tokens_only?(%{unpriced_unit: :tokens, cost_usd: nil, unpriced: n}),
    do: is_integer(n) and n > 0

  defp unpriced_tokens_only?(_row), do: false

  defp unpriced_requests(%{unpriced_unit: :requests, unpriced: n}) when is_integer(n), do: n
  defp unpriced_requests(_row), do: nil

  # The estimated part of Spend, as `cost_parts/1` words it. The row carries
  # the amount, not a request count for it: any positive amount counts.
  defp cost_counters(%{estimated_cost_usd: %Decimal{} = usd}),
    do: if(Decimal.gt?(usd, 0), do: %{estimated_rows: 1, estimated_cost_usd: usd})

  defp cost_counters(_row), do: nil

  defp billed_tokens(%{tokens: tokens}) when is_integer(tokens), do: nil
  defp billed_tokens(row), do: AIBOMTables.tokens(row)

  defp unit_label(:requests, 1), do: "request"
  defp unit_label(:requests, _n), do: "requests"
  defp unit_label(:calls, 1), do: "call"
  defp unit_label(:calls, _n), do: "calls"

  defp use_title(%{errors: errors, sessions: sessions}) do
    [errors && "#{delimit(errors)} errors", sessions && "#{delimit(sessions)} sessions"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  # A confidence that only repeats the basis ("Inferred", "inferred") says
  # nothing the line above it has not.
  defp confidence_line?(%{confidence: nil}), do: false

  defp confidence_line?(%{confidence: confidence, basis: basis}),
    do: confidence != Atom.to_string(basis)

  # Where a model's version came from, or why it has none although
  # providers reported ids: several in the window are a list, not a version.
  defp version_note(%{version_source: "provider_reported"}), do: "the one provider-reported id"
  defp version_note(%{version_source: "operator_profile"}), do: "the operator profile's revision"

  defp version_note(%{facts: %{provider_reported_models: %{value: ids}}})
       when map_size(ids) > 1,
       do: "none, as #{delimit(map_size(ids))} ids were reported"

  defp version_note(_row), do: nil

  # How many distinct definitions a tool, or bodies a skill, had in the
  # period, so a definition that changed underneath shows at a glance.
  defp definitions_line(%{kind: :tool, facts: %{definitions_distinct: %{value: n}}}),
    do: if(n == 1, do: "1 definition", else: "#{delimit(n)} definitions")

  defp definitions_line(%{kind: :skill, facts: %{bodies_distinct: %{value: n}}}),
    do: if(n == 1, do: "1 body", else: "#{delimit(n)} bodies")

  defp definitions_line(_row), do: nil

  defp drifted?(%{facts: %{definitions_distinct: %{value: n}}}) when n > 1, do: true
  defp drifted?(%{facts: %{bodies_distinct: %{value: n}}}) when n > 1, do: true
  defp drifted?(_row), do: false

  defp dash(nil), do: "—"
  defp dash(value), do: value

  defp seen(nil), do: "—"
  defp seen(at), do: TimeText.display(at, :short)

  defp scope_line(filter, nil, _rows), do: ScopeLine.read(filter, nil, nil)

  defp scope_line(filter, read_at, rows),
    do: ScopeLine.read(filter, {length(rows), "component"}, read_at)

  defp empty_reason(filter), do: Filters.empty_reason(filter, @filter_opts)
  defp empty_title(filter, noun), do: Filters.empty_title(filter, @filter_opts, noun)
end
