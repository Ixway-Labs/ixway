defmodule IxwayWeb.ApplicationLive.Index do
  @moduledoc """
  The project-scoped application catalog, telemetry-quality readout, and
  telemetry credential manager.

  A credential's plaintext is assigned only to the LiveView that created it.
  The token disappears when the operator dismisses it; list and refresh paths
  can recover only the hashed credential row.
  """

  use IxwayWeb, :live_view

  alias Ixway.Admin
  alias Ixway.Execution
  alias Ixway.Execution.Queries
  alias IxwayWeb.{AccessPolicy, AsyncRead, Drill, Terms}
  alias IxwayWeb.{ScopeLine, Terms, TimeText}

  @impl true
  def mount(params, _session, socket) do
    caller = socket.assigns.current_scope
    catalog? = AccessPolicy.full_dashboard?(caller)
    mine? = !catalog? or params["scope"] == "mine"
    socket = assign(socket, catalog?: catalog?, mine?: mine?, page_title: "Applications")

    if mine? do
      {:ok, socket |> AsyncRead.init() |> read_custody()}
    else
      catalog(socket, params)
    end
  end

  defp read_custody(socket) do
    caller = socket.assigns.current_scope
    AsyncRead.start(socket, fn -> Ixway.MyUsage.applications(caller) end)
  end

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp catalog(socket, params) do
    project = Execution.project_scope(params["project"])

    {:ok,
     socket
     |> assign(:project, project)
     |> assign(:projects, Execution.list_projects())
     |> assign(:credentials, Admin.list_telemetry_credentials(project.id))
     |> assign(:credential_form, credential_form())
     |> assign(:minted_credential, nil)
     |> assign(:applications, Queries.applications(project.id))
     |> assign(:quality, Queries.quality(project.id))
     |> assign(:read_at, DateTime.utc_now())}
  end

  defp authorized_handle_event("mint_telemetry_credential", %{"credential" => params}, socket) do
    scopes = params |> Map.get("scopes", []) |> List.wrap() |> Enum.uniq()

    if scopes == [] do
      {:noreply,
       socket
       |> put_flash(:error, "Choose at least one telemetry scope.")
       |> assign(:credential_form, credential_form(params))}
    else
      create_credential(socket, params, scopes)
    end
  end

  defp authorized_handle_event("dismiss_telemetry_token", _params, socket) do
    {:noreply, assign(socket, :minted_credential, nil)}
  end

  defp authorized_handle_event(
         "revoke_telemetry_credential",
         %{"credential_id" => credential_id},
         socket
       ) do
    case Admin.revoke_telemetry_credential(socket.assigns.project.id, credential_id) do
      {:ok, credential} ->
        {:noreply,
         socket
         |> put_flash(:info, "Revoked #{credential.name}.")
         |> load_credentials()}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "No such telemetry credential.")}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, "Could not revoke credential: #{errors(changeset)}")}
    end
  end

  @impl true
  def render(%{mine?: true} = assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:applications}
    >
      <IxwayWeb.ApplicationLive.Custody.section
        current_scope={@current_scope}
        loading?={@loading?}
        catalog?={@catalog?}
        failed={@failed}
        read_at={@read_at}
        apps={assigns[:apps]}
        runs={assigns[:runs]}
      />
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:applications}
    >
      <.page_heading
        title="Applications"
        scope={ScopeLine.read(nil, {@quality.traces, "run"}, @read_at, extra: [@project.name])}
        ask={%{page: "Applications", project: @project.name}}
        current_scope={@current_scope}
      >
        <:info label="About applications">
          Instrumented execution joined to exact gateway spend. Uninstrumented traffic remains on
          Requests and Sessions.
        </:info>
      </.page_heading>
      <Layouts.page_tabs active={:applications} current_scope={@current_scope} />
      <IxwayWeb.ApplicationLive.Custody.scope_tabs mine={false} />

      <form method="get" class="mb-4 max-w-sm" id="application-project-picker">
        <.input
          type="select"
          name="project"
          value={@project.id}
          label="Telemetry project"
          options={Enum.map(@projects, &{&1.name, &1.id})}
        />
        <button class="btn btn-primary btn-sm mt-2">Open project</button>
      </form>

      <div class="ix-stats" id="execution-quality">
        <%!--
          drill: none — project-wide scalars over every application; runs are
          listed per application, and the catalog below is their breakdown
          (ADR-0064 §2.4: conflicts and orphaned spans have no landing at all)
        --%>
        <.stat
          label="Runs"
          tone={:hero}
          hint={coverage(@quality.correlated_traces, @quality.traces, "correlated")}
        >
          <.metric_number value={@quality.traces} />
        </.stat>
        <.stat label="Spans" hint={"#{delimit(@quality.orphan_spans)} orphaned"}>
          <.metric_number value={@quality.spans} />
        </.stat>
        <.stat label="Retained" hint="detail · content">
          <:info label="About retention">
            Detail coverage (topology is retained independently) and content coverage (a separate
            project sampling control).
          </:info>
          {percent(@quality.detail_coverage)} · {percent(@quality.content_coverage)}
        </.stat>
        <.stat
          label="Outcomes"
          hint={coverage(@quality.outcome_traces, @quality.traces, "reported")}
        >
          <.metric_number value={@quality.outcomes} />
        </.stat>
        <.stat
          label="Conflicts"
          hint="identity conflicts"
          tone={if @quality.conflicts > 0, do: :danger, else: :neutral}
        >
          <.metric_number value={@quality.conflicts} />
        </.stat>
      </div>

      <.empty_state
        :if={@applications == []}
        reason={:none_yet}
        title="No application traces yet"
      >
        Send OTLP traces to <code class="font-mono">POST /v1/traces</code>
        with a project telemetry credential.
      </.empty_state>

      <.live_component
        :if={@applications != []}
        module={IxwayWeb.DataTable}
        id="application-catalog"
        rows={@applications}
        row_id={& &1.app.id}
        row_drill={&Drill.to({:application, &1.app.id, @project.id}, %{via: :applications})}
      >
        <:col
          :let={row}
          label="Application"
          sort={&String.downcase(qualified_name(&1.app))}
          field={:name}
          class="font-medium"
        >
          {qualified_name(row.app)}
        </:col>
        <:col :let={row} label="Runs" sort={:runs} align="right" class="tabular-nums">
          {delimit(row.runs)}
        </:col>
        <:col :let={row} label="Sampling" sort={&sampled_share/1} field={:sampled}>
          {coverage(row.sampled_runs, row.runs, "detailed")} · {coverage(
            row.content_runs,
            row.runs,
            "content"
          )}
        </:col>
        <:col :let={row} label="Outcomes" sort={:successful_outcomes} field={:successes}>
          {"#{delimit(row.successful_outcomes)}/#{delimit(row.eligible_outcomes)} eligible successes"}
        </:col>
        <:col
          :let={row}
          label={Terms.measure(:spend)}
          sort={&cost_key/1}
          field={:cost_usd}
          align="right"
        >
          <.money amount={row.cost_usd} unpriced_count={row.unpriced_requests} />
        </:col>
        <:col
          :let={row}
          label={Terms.measure(:last_activity)}
          sort={:last_run_at}
          class="text-sm text-base-content/60"
        >
          {datetime(row.last_run_at)}
        </:col>
      </.live_component>

      <div
        :if={@minted_credential}
        id="minted-telemetry-token"
        class="alert alert-success items-start"
      >
        <.icon name="hero-key" class="size-5 shrink-0" />
        <div class="min-w-0 flex-1">
          <p class="font-semibold">Telemetry credential “{@minted_credential.name}” created</p>
          <p class="text-sm">
            This is the only time the token is shown. Only its SHA-256 is stored, so copy it now.
          </p>
          <pre
            class="mt-2 overflow-x-auto rounded-box bg-base-100 p-2 text-xs text-base-content"
            phx-no-curly-interpolation
          ><%= @minted_credential.token %></pre>
        </div>
        <button
          id="dismiss-telemetry-token"
          phx-click="dismiss_telemetry_token"
          class="btn btn-sm"
        >
          Done
        </button>
      </div>

      <.panel
        title="Telemetry credentials"
        subtitle="Ingest and annotation access"
      >
        <:info label="About telemetry credentials">
          Project-scoped. Trace scope admits OTLP at POST /v1/traces; annotation scope reports
          outcomes, feedback and artifacts. These ixt_ credentials cannot proxy model traffic or
          administer the gateway.
        </:info>
        <.empty_state
          :if={@credentials == []}
          reason={:none_yet}
          title="No telemetry credentials"
        >
          Mint a least-privilege credential for an SDK or OpenTelemetry collector.
        </.empty_state>

        <%!-- drill: none — admin rows; a credential has no page and its traffic is the project's --%>
        <.live_component
          :if={@credentials != []}
          module={IxwayWeb.DataTable}
          id="telemetry-credentials"
          rows={@credentials}
          row_id={& &1.id}
        >
          <:col :let={credential} label="Name" sort={:name} class="font-medium">
            {credential.name}
          </:col>
          <:col :let={credential} label="Scopes">
            <span :for={scope <- credential.scopes} class="badge badge-ghost badge-sm mr-1">
              {scope}
            </span>
          </:col>
          <:col :let={credential} label="Status" sort={:status}>
            <span class={credential_status_class(credential.status)}>{credential.status}</span>
          </:col>
          <:col
            :let={credential}
            label="Created"
            sort={:inserted_at}
            class="text-xs text-base-content/60"
          >
            {datetime(credential.inserted_at)}
          </:col>
          <:col :let={credential} label="Actions" align="right">
            <button
              :if={credential.status == "active"}
              id={"revoke-telemetry-credential-#{credential.id}"}
              phx-click="revoke_telemetry_credential"
              phx-value-credential_id={credential.id}
              data-confirm={"Revoke #{credential.name}? Telemetry using it will stop immediately."}
              class="btn btn-ghost btn-xs text-error"
            >
              Revoke
            </button>
          </:col>
        </.live_component>

        <div class="border-t border-base-300 p-4">
          <.form
            for={@credential_form}
            id="mint-telemetry-credential-form"
            phx-submit="mint_telemetry_credential"
            class="flex flex-wrap items-end gap-4"
          >
            <.input
              field={@credential_form[:name]}
              label="Credential name"
              placeholder="production-collector"
              maxlength="120"
              required
            />

            <fieldset class="mb-2">
              <legend class="label mb-1">Scopes</legend>
              <div class="flex min-h-10 items-center gap-4">
                <label :for={scope <- ~w(traces annotations)} class="label cursor-pointer gap-2">
                  <input
                    type="checkbox"
                    id={"telemetry-scope-#{scope}"}
                    name={@credential_form[:scopes].name <> "[]"}
                    value={scope}
                    checked={scope_selected?(@credential_form, scope)}
                    class="checkbox checkbox-sm"
                  />
                  {scope}
                </label>
              </div>
            </fieldset>

            <div class="mb-2">
              <.button variant="primary">Mint credential</.button>
            </div>
          </.form>
        </div>
      </.panel>
    </Layouts.app>
    """
  end

  defp qualified_name(%{service_namespace: "", name: name}), do: name
  defp qualified_name(app), do: app.service_namespace <> "/" <> app.name

  defp sampled_share(%{runs: runs} = row) when runs > 0, do: row.sampled_runs / runs
  defp sampled_share(_row), do: nil

  defp cost_key(%{cost_usd: %Decimal{} = cost}), do: Decimal.to_float(cost)
  defp cost_key(%{cost_usd: cost}), do: cost

  defp create_credential(socket, params, scopes) do
    attrs = %{name: params["name"], scopes: scopes}

    case Admin.create_telemetry_credential(socket.assigns.project.id, attrs) do
      {:ok, credential, token} ->
        {:noreply,
         socket
         |> assign(:minted_credential, %{name: credential.name, token: token})
         |> assign(:credential_form, credential_form())
         |> load_credentials()}

      {:error, changeset} ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not mint credential: #{errors(changeset)}")
         |> assign(:credential_form, credential_form(params))}
    end
  end

  defp load_credentials(socket) do
    assign(
      socket,
      :credentials,
      Admin.list_telemetry_credentials(socket.assigns.project.id)
    )
  end

  defp credential_form(params \\ %{"scopes" => ~w(traces annotations)}) do
    to_form(params, as: :credential)
  end

  defp scope_selected?(form, scope), do: scope in List.wrap(form[:scopes].value)

  defp credential_status_class("active"), do: "badge badge-success badge-sm"
  defp credential_status_class(_status), do: "badge badge-ghost badge-sm"

  defp errors(changeset) do
    changeset
    |> IxwayWeb.ChangesetErrors.to_map()
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  defp coverage(_part, 0, label), do: "no #{label} runs"
  defp coverage(part, total, label), do: "#{percent_of(part, total)} #{label}"
  defp datetime(nil), do: "—"
  defp datetime(value), do: TimeText.display(value, :second)
  @impl true
  def handle_event("refresh", _, %{assigns: %{mine?: true}} = socket),
    do: {:noreply, read_custody(socket)}

  def handle_event(_event, _params, %{assigns: %{mine?: true}} = socket), do: {:noreply, socket}

  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
