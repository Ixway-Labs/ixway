defmodule IxwayWeb.WorkspaceLive do
  @moduledoc "Project-scoped reporting and personal credential setup."
  use IxwayWeb, :live_view
  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  alias Ixway.{Access, Admin, Harness, Workspace}
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.CaptureBody
  alias Ixway.Query
  alias Ixway.Query.Scope
  alias IxwayWeb.{Breakdown, ScopeLine}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Workspace")
     |> assign(:project_id, nil)
     |> assign(:result, nil)
     |> assign(:model_colors, %{})
     |> assign(:read_at, nil)
     |> assign(:request, nil)
     |> assign(:capture, nil)
     |> assign(:request_body, nil)
     |> assign(:issued_token, nil)
     |> assign(:bundle, nil)
     |> assign(:error, nil)
     |> assign(:key_form, to_form(%{"name" => ""}))
     |> assign(:harness_form, to_form(%{"name" => "", "dialect" => "anthropic"}, as: "harness"))
     |> load_projects()}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    caller = socket.assigns.current_scope
    request = Workspace.request(caller, id)

    if request do
      capture = Workspace.capture(caller, id)

      {:noreply,
       assign(socket,
         request: request,
         capture: capture,
         request_body: if(capture, do: CaptureBody.request_body(capture))
       )}
    else
      {:noreply,
       socket |> put_flash(:error, "No such request.") |> push_navigate(to: ~p"/workspace")}
    end
  end

  def handle_params(_params, _uri, socket),
    do: {:noreply, assign(socket, request: nil, capture: nil, request_body: nil)}

  @impl true
  def handle_event(event, _params, %{assigns: %{issued_token: token, bundle: bundle}} = socket)
      when event in ~w(issue_key harness) and (not is_nil(token) or not is_nil(bundle)),
      do: {:noreply, socket}

  def handle_event("project", %{"project_id" => id}, socket) do
    projects = Workspace.projects(socket.assigns.current_scope)

    if Enum.any?(projects, &(&1.id == id)) do
      {:noreply,
       socket
       |> assign(projects: projects, project_id: id, issued_token: nil, bundle: nil)
       |> assign(:project_form, to_form(%{"project_id" => id}))
       |> refresh_access_controls()
       |> report()}
    else
      {:noreply,
       socket |> assign(:error, "This project is outside your access.") |> assign(:result, nil)}
    end
  end

  def handle_event("issue_key", %{"name" => name}, socket) when is_binary(name) do
    attrs = %{name: name, project_id: socket.assigns.project_id}

    case Admin.create_key(socket.assigns.current_scope, attrs) do
      {:ok, _key, token} ->
        {:noreply,
         socket
         |> assign(issued_token: token, bundle: nil, key_form: to_form(%{"name" => ""}))
         |> report()}

      {:error, _} ->
        {:noreply,
         assign(socket,
           key_form: to_form(%{"name" => name}),
           error: "Could not create this key. Check its name and sign in again before retrying."
         )}
    end
  end

  def handle_event("clear_token", _, socket),
    do: {:noreply, assign(socket, issued_token: nil, bundle: nil)}

  def handle_event("revoke_key", %{"name" => name}, socket) when is_binary(name) do
    case Keys.revoke_key(socket.assigns.current_scope, name) do
      {:ok, _} ->
        {:noreply, socket |> assign(issued_token: nil, bundle: nil) |> report()}

      _ ->
        {:noreply,
         assign(
           socket,
           :error,
           "No such key, or current permission and recent authentication are required."
         )}
    end
  end

  def handle_event(
        "harness",
        %{"harness" => %{"name" => name, "dialect" => dialect} = params},
        socket
      )
      when is_binary(name) and is_binary(dialect) do
    params = Map.take(params, ~w(name dialect))

    attrs =
      Map.merge(params, %{
        "project_id" => socket.assigns.project_id,
        "login" => "client",
        "base_url" => IxwayWeb.Endpoint.url()
      })

    case Harness.create_bundle(socket.assigns.current_scope, attrs) do
      {:ok, bundle} ->
        {:noreply,
         socket
         |> assign(
           bundle: bundle,
           issued_token: nil,
           harness_form: to_form(params, as: "harness")
         )
         |> report()}

      _ ->
        {:noreply,
         assign(socket,
           harness_form: to_form(params, as: "harness"),
           error:
             "Could not connect this tool. Use a unique name and sign in again before retrying."
         )}
    end
  end

  def handle_event(event, _params, socket)
      when event in ~w(project issue_key revoke_key harness project_policy project_config create_project),
      do: invalid_submission(socket)

  defp invalid_submission(socket),
    do:
      {:noreply, assign(socket, :error, "The form could not be submitted. Reload and try again.")}

  defp load_projects(socket) do
    projects = Workspace.projects(socket.assigns.current_scope)
    selected = socket.assigns.project_id

    selected =
      if Enum.any?(projects, &(&1.id == selected)),
        do: selected,
        else: projects |> List.first() |> then(&(&1 && &1.id))

    socket
    |> assign(:projects, projects)
    |> assign(:keys, [])
    |> assign(:project_id, selected)
    |> refresh_access_controls()
    |> assign(:project_form, to_form(%{"project_id" => selected}))
    |> assign(issued_token: nil, bundle: nil, request: nil, capture: nil, request_body: nil)
    |> report()
  end

  defp report(%{assigns: %{project_id: nil}} = socket),
    do:
      assign(socket,
        result: nil,
        model_colors: %{},
        issued_token: nil,
        bundle: nil,
        keys: [],
        error: nil
      )

  defp report(socket) do
    project = Enum.find(socket.assigns.projects, &(&1.id == socket.assigns.project_id))

    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "where" => %{"project" => %{"eq" => project.slug}},
      "group_by" => ["model"],
      "aggregate" => [%{"count" => true}, %{"sum" => "cost_usd", "as" => "spend"}]
    }

    socket =
      assign(
        socket,
        :keys,
        Workspace.keys(socket.assigns.current_scope, socket.assigns.project_id)
      )

    case Query.run(
           spec,
           Scope.for_caller(socket.assigns.current_scope) |> Scope.restrict([project.id])
         ) do
      {:ok, result} ->
        socket
        |> assign(:result, result)
        |> assign(:model_colors, model_colors(result))
        |> assign(:read_at, DateTime.utc_now())
        |> assign(:error, nil)

      {:error, _} ->
        socket
        |> assign(:result, nil)
        |> assign(:model_colors, %{})
        |> assign(
          :error,
          "Activity is unavailable for this project. Try again or choose another project."
        )
    end
  end

  @doc "Refresh the selected project's visible controls after project or authority changes."
  @spec refresh_access_controls(socket :: Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def refresh_access_controls(socket) do
    project = Enum.find(socket.assigns.projects, &(&1.id == socket.assigns.project_id))

    eligible =
      project && project.id in Access.projects(socket.assigns.current_scope, :credential_issue)

    assign(socket,
      selected_project: project,
      credential_eligible: eligible,
      can_issue:
        project && Access.allowed?(socket.assigns.current_scope, :credential_issue, project.id),
      show_project_setup: Access.allowed?(socket.assigns.current_scope, :operator_read),
      personal_activity:
        project && not Access.allowed?(socket.assigns.current_scope, :aggregate_read, project.id)
    )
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
      active={:workspace}
    >
      <div id="workspace" class="mx-auto max-w-6xl space-y-6">
        <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <.page_heading
            title="Workspace"
            scope={
              ScopeLine.read(
                :week,
                {@result && activity_requests(@result), "request"},
                @read_at
              )
            }
          >
            <:info label="About the workspace">
              Your projects, spend by model and connections in one place. Activity is the project's
              requests over the last seven days.
            </:info>
            <:aside>
              <span class="badge badge-ghost badge-sm">{role_label(@current_scope.role)}</span>
            </:aside>
          </.page_heading>
          <nav class="flex flex-wrap gap-2" aria-label="Workspace actions">
            <.link navigate={~p"/me/keys"} class="btn btn-outline btn-sm">
              <.icon name="hero-key" class="size-4" /> API keys
            </.link>
            <.link navigate={~p"/explore"} class="btn btn-outline btn-sm">
              <.icon name="hero-magnifying-glass" class="size-4" /> Explore activity
            </.link>
            <.link
              :if={IxwayWeb.AccessPolicy.access_management_read?(@current_scope)}
              navigate={~p"/configure/access"}
              class="btn btn-ghost btn-sm"
            >Manage access</.link>
          </nav>
        </div>

        <div :if={@error} id="workspace-error" role="alert" class="alert alert-error">
          <.icon name="hero-exclamation-circle" class="size-5 shrink-0" />
          <span>{@error}</span>
        </div>

        <.panel :if={@projects == []} id="workspace-empty" title="Your projects">
          <.empty_state reason={:withheld} title="No projects yet">
            <p :if={@show_project_setup}>Projects are created under Settings › Access › Projects.</p>
            <p :if={!@show_project_setup}>Ask your organization owner for project access.</p>
          </.empty_state>
        </.panel>

        <.panel :if={@selected_project} id="workspace-project-panel" title="Project">
          <div class="grid gap-4 p-4 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center">
            <.form for={@project_form} phx-change="project" id="workspace-project">
              <.input
                field={@project_form[:project_id]}
                id="workspace-project-id"
                type="select"
                label="Selected project"
                options={Enum.map(@projects, &{&1.name, &1.id})}
              />
            </.form>
            <div class="flex items-center gap-2 text-xs text-base-content/60">
              <span class="badge badge-success badge-sm badge-outline text-base-content">Active</span>
            </div>
          </div>
        </.panel>

        <%!-- drill: none — project totals; the spend by model panel below supplies the breakdown --%>
        <.overview :if={@selected_project} activity={activity_summary(@result)} />

        <Breakdown.breakdown
          :if={@selected_project}
          id="workspace-spend"
          panel_id="workspace-activity"
          title="Spend by model"
          rows={model_rows(@result)}
          unit={:usd}
          caption="spend"
          colors={@model_colors}
          heading="Model"
          measure={IxwayWeb.Terms.measure(:spend)}
          columns={[%{label: "Requests", field: :requests, unit: :count}]}
        >
          <:controls>
            <p class="border-b border-base-300 px-4 py-3 text-xs text-base-content/60">
              {if @personal_activity,
                do: "Activity from your personal keys.",
                else: "Activity available to you in this project."}
            </p>
          </:controls>
          <:empty>
            <.empty_state
              :if={@result && @result.rows == []}
              reason={:window}
              title="No activity in this window"
            >
              Requests will appear here when your tools use this project.
            </.empty_state>
            <.empty_state :if={!@result} reason={:withheld} title="Activity is unavailable">
              Try again or choose another project.
            </.empty_state>
          </:empty>
          <:table>
            <div class="overflow-x-auto">
              <%!-- drill: none — project model totals; Explore above provides detailed filtering --%>
              <.live_component
                module={IxwayWeb.DataTable}
                id="workspace-models"
                rows={@result.rows}
                row_id={&Base.url_encode64(Jason.encode!(&1["model"]), padding: false)}
                label="Project model totals"
              >
                <:col :let={row} label="Model" field="model" sort={& &1["model"]}>
                  <span class="font-medium">{row["model"] || IxwayWeb.Terms.missing(:model)}</span>
                </:col>
                <:col :let={row} label="Requests" field="count" sort={& &1["count"]}>
                  <.metric_number value={row["count"]} />
                </:col>
                <:col
                  :let={row}
                  label={IxwayWeb.Terms.measure(:spend)}
                  field="spend"
                  sort={&IxwayWeb.DataTable.query_value(&1["spend"], :decimal)}
                >
                  <.money amount={row["spend"]} unpriced_count={row["unpriced_cost_usd"]} />
                </:col>
                <:col
                  :let={row}
                  label="Unpriced requests"
                  field="unpriced_cost_usd"
                  sort={& &1["unpriced_cost_usd"]}
                >
                  <.metric_number value={row["unpriced_cost_usd"]} />
                </:col>
              </.live_component>
            </div>
          </:table>
        </Breakdown.breakdown>

        <.panel
          :if={@credential_eligible}
          id="workspace-credentials"
          title="Keys & connections"
          subtitle={@selected_project.name}
        >
          <div class="space-y-5 p-4">
            <div
              :if={!@can_issue}
              id="workspace-credential-reauthenticate"
              class="rounded-box border border-info/30 bg-info/5 p-4"
              role="status"
            >
              <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                <div class="flex items-start gap-3">
                  <.icon name="hero-lock-closed" class="mt-0.5 size-5 shrink-0 text-info" />
                  <p class="text-sm">Sign in again to create or manage keys for this project.</p>
                </div>
                <.link
                  href={IxwayWeb.AccessPolicy.authentication_path(@current_scope, "/workspace")}
                  class="btn btn-sm btn-outline shrink-0"
                >Sign in again</.link>
              </div>
            </div>
            <div :if={!@issued_token && !@bundle} class="grid gap-6 lg:grid-cols-2">
              <div class="min-w-0 space-y-3">
                <h3 class="text-sm font-semibold">Personal inference key</h3>
                <p class="text-xs text-base-content/60">
                  Use a key with an SDK or another model client.
                </p>
                <.form for={@key_form} id="workspace-key" phx-submit="issue_key" class="space-y-3">
                  <.input
                    field={@key_form[:name]}
                    id="workspace-key-name"
                    label="Key name"
                    placeholder="my-application"
                    maxlength="100"
                    required
                  />
                  <.button disabled={!@can_issue} phx-disable-with="Creating…" variant="primary">Create key</.button>
                </.form>
              </div>
              <div class="min-w-0 space-y-3">
                <h3 class="text-sm font-semibold">Connect a tool</h3>
                <p class="text-xs text-base-content/60">
                  Keep your tool's provider login and add model and telemetry credentials.
                  <.link
                    :if={IxwayWeb.AccessPolicy.discoverable?(IxwayWeb.HarnessLive, @current_scope)}
                    id="workspace-connect-harness"
                    navigate={~p"/me/keys/connect"}
                    class="link"
                  >For a gateway-held provider credential, use Connect a harness.</.link>
                </p>
                <.form
                  for={@harness_form}
                  id="workspace-harness"
                  phx-submit="harness"
                  class="space-y-3"
                >
                  <div class="grid gap-3 sm:grid-cols-2">
                    <.input
                      field={@harness_form[:name]}
                      id="workspace-harness-name"
                      label="Connection name"
                      placeholder="my-tool"
                      maxlength="100"
                      required
                    />
                    <.input
                      field={@harness_form[:dialect]}
                      id="workspace-harness-api"
                      type="select"
                      label="Tool"
                      options={[
                        {"Claude Code", "anthropic"},
                        {"Codex", "responses"},
                        {"OpenAI Chat / SDK", "openai_chat"}
                      ]}
                    />
                  </div>
                  <.button disabled={!@can_issue} phx-disable-with="Connecting…">Create connection</.button>
                </.form>
              </div>
            </div>

            <div
              :if={@can_issue && @issued_token}
              id="workspace-issued-key"
              phx-hook="CredentialReceipt"
              role="region"
              aria-labelledby="workspace-issued-key-title"
              class="min-w-0 space-y-3 rounded-box border border-primary/30 bg-primary/5 p-4"
            >
              <div class="flex flex-wrap items-start justify-between gap-3">
                <div>
                  <h3
                    id="workspace-issued-key-title"
                    tabindex="-1"
                    data-credential-heading
                    class="scroll-mt-24 break-words text-sm font-semibold"
                  >
                    Your key is ready
                  </h3><p class="mt-1 text-xs text-base-content/60">
                    Copy this key now. It is shown once.
                  </p>
                </div>
                <.button
                  id="workspace-dismiss-key"
                  type="button"
                  phx-click="clear_token"
                  class="btn btn-ghost btn-sm"
                >Done</.button>
              </div>
              <.copy_block
                id="workspace-key-token"
                secret
                value={@issued_token}
                label="inference key"
                wrap
              />
              <p class="text-xs text-base-content/60">
                Use it as <code class="font-mono">Authorization: Bearer &lt;key&gt;</code>.
              </p>
            </div>

            <div
              :if={@can_issue && @bundle}
              id="workspace-bundle"
              phx-hook="CredentialReceipt"
              role="region"
              aria-labelledby="workspace-bundle-title"
              class="min-w-0 space-y-4 rounded-box border border-primary/30 bg-primary/5 p-4"
            >
              <div class="flex flex-wrap items-start justify-between gap-3">
                <div>
                  <h3
                    id="workspace-bundle-title"
                    tabindex="-1"
                    data-credential-heading
                    class="scroll-mt-24 break-words text-sm font-semibold"
                  >
                    {@bundle.name} is ready
                  </h3><p class="mt-1 text-xs text-base-content/60">
                    Copy these credentials and configuration now. They are shown once.
                  </p>
                </div>
                <.button
                  id="workspace-dismiss-bundle"
                  type="button"
                  phx-click="clear_token"
                  class="btn btn-ghost btn-sm"
                >Done</.button>
              </div>
              <div class="grid gap-4 lg:grid-cols-2">
                <div class="min-w-0 space-y-2">
                  <p class="text-xs font-medium">Inference key</p><.copy_block
                    id="workspace-bundle-model-token"
                    secret
                    value={@bundle.model_token}
                    label="inference key"
                    wrap
                  />
                </div>
                <div class="min-w-0 space-y-2">
                  <p class="text-xs font-medium">Telemetry credential</p><.copy_block
                    id="workspace-bundle-telemetry-token"
                    secret
                    value={@bundle.telemetry_token}
                    label="telemetry credential"
                    wrap
                  />
                </div>
                <div class="min-w-0 space-y-2">
                  <p class="text-xs font-medium">Tool configuration</p><.copy_block
                    id="workspace-tool-configuration"
                    value={@bundle.configuration[@bundle.dialect]}
                    label="tool configuration"
                  />
                </div>
                <div class="min-w-0 space-y-2">
                  <p class="text-xs font-medium">{telemetry_title(@bundle.dialect)}</p><p
                    :if={@bundle.dialect == "anthropic"}
                    id="workspace-telemetry-configuration-note"
                    class="text-xs text-base-content/60"
                  >
                    {Harness.claude_code_telemetry_placement()}
                  </p><.copy_block
                    id="workspace-telemetry-configuration"
                    value={@bundle.configuration[Harness.telemetry_key(@bundle.dialect)]}
                    label="telemetry configuration"
                  />
                </div>
                <div :if={@bundle.dialect == "responses"} class="min-w-0 space-y-2">
                  <p class="text-xs font-medium">Codex telemetry (config.toml)</p><.copy_block
                    id="workspace-codex-telemetry-configuration"
                    value={@bundle.configuration["codex_telemetry"]}
                    label="Codex telemetry configuration"
                  />
                </div>
              </div>
            </div>

            <div :if={@can_issue} class="border-t border-base-300 pt-4">
              <h3 class="mb-3 text-sm font-semibold">Project keys</h3>
              <.empty_state :if={@keys == []} reason={:none_yet} title="No keys yet">
                Create a key or connection above to start sending requests.
              </.empty_state>
              <div :if={@keys != []} class="overflow-x-auto">
                <.live_component
                  module={IxwayWeb.DataTable}
                  id="workspace-keys"
                  rows={@keys}
                  row_id={& &1.id}
                  label="Project keys"
                >
                  <:col :let={key} label="Name" sort={:name}>
                    <span class="break-all font-medium">{key.name}</span>
                  </:col>
                  <:col :let={key} label="Type" sort={:custody_kind}>
                    {String.capitalize(key.custody_kind)}
                  </:col>
                  <:col :let={key} label="Status" sort={:status}>
                    <span class={[
                      "badge badge-sm",
                      if(key.status == "active",
                        do: "badge-success badge-outline text-base-content",
                        else: "badge-ghost"
                      )
                    ]}>{String.capitalize(key.status)}</span>
                  </:col>
                  <:col :let={key} label="Actions">
                    <.button
                      :if={key.status == "active"}
                      type="button"
                      phx-click="revoke_key"
                      phx-value-name={key.name}
                      class="btn btn-ghost btn-xs text-error"
                      aria-label={"Revoke #{key.name}"}
                      data-confirm="Revoke this key for new requests?"
                    >Revoke</.button>
                  </:col>
                </.live_component>
              </div>
            </div>
          </div>
        </.panel>

        <.panel :if={@request} id="workspace-request" title="Request details">
          <div class="space-y-4 p-4">
            <dl class="grid gap-4 text-sm sm:grid-cols-3">
              <div class="min-w-0">
                <dt class="text-xs text-base-content/60">Request ID</dt><dd class="mt-1 break-all font-mono text-xs">
                  {@request.id}
                </dd>
              </div>
              <div>
                <dt class="text-xs text-base-content/60">Status</dt><dd class="mt-1">
                  <.status_badge status={@request.status} />
                </dd>
              </div>
              <div class="min-w-0">
                <dt class="text-xs text-base-content/60">Model</dt><dd class="mt-1 break-all">
                  {@request.resolved_model || IxwayWeb.Terms.missing(:model)}
                </dd>
              </div>
            </dl>
            <details :if={@request_body} id="workspace-request-content" class="min-w-0">
              <summary class="cursor-pointer text-sm font-medium">Request content</summary>
              <div class="mt-3 max-h-96 overflow-auto">
                <.copy_block
                  id="workspace-request-body"
                  value={@request_body}
                  label="request content"
                />
              </div>
            </details>
            <p :if={!@request_body} class="text-sm text-base-content/60">
              Content is unavailable or outside your access.
            </p>
            <.link navigate={~p"/workspace"} class="btn btn-ghost btn-sm">Back to workspace</.link>
          </div>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  defp overview(assigns) do
    ~H"""
    <div id="workspace-overview" class="grid gap-4 sm:grid-cols-3">
      <%!-- drill: none — project totals; spend by model below supplies the breakdown --%>
      <.stat
        id="workspace-request-count"
        label="Requests"
        icon="hero-arrow-path"
      >
        <.metric_number value={@activity.requests} />
      </.stat>
      <.stat
        id="workspace-known-spend"
        label={IxwayWeb.Terms.measure(:spend)}
        icon="hero-currency-dollar"
      >
        <.money amount={@activity.spend} unpriced_count={@activity.unpriced} />
      </.stat>
      <.stat id="workspace-model-count" label="Models used" icon="hero-cube">
        <.metric_number value={@activity.models} />
      </.stat>
    </div>
    """
  end

  # The model rows of the project's seven days, as the breakdown panel draws
  # them. A model with no priced requests carries no amount, never zero.
  defp model_rows(nil), do: []

  defp model_rows(result) do
    for row <- result.rows do
      %{
        label: row["model"] || IxwayWeb.Terms.missing(:model),
        key: row["model"] || IxwayWeb.Terms.missing(:model),
        value: row["spend"],
        unpriced: is_nil(row["spend"]),
        unpriced_count: row["unpriced_cost_usd"],
        requests: row["count"]
      }
    end
  end

  defp model_colors(result),
    do:
      Breakdown.colors(
        Enum.map(result.rows, &{&1["model"] || IxwayWeb.Terms.missing(:model), &1["spend"]})
      )

  defp activity_requests(result), do: Enum.sum_by(result.rows, &(&1["count"] || 0))

  defp activity_summary(nil), do: %{requests: nil, spend: nil, unpriced: 0, models: nil}

  defp activity_summary(result) do
    Enum.reduce(
      result.rows,
      %{requests: 0, spend: nil, unpriced: 0, models: length(result.rows)},
      fn row, totals ->
        %{
          totals
          | requests: totals.requests + (row["count"] || 0),
            spend: add_money(totals.spend, row["spend"]),
            unpriced: totals.unpriced + (row["unpriced_cost_usd"] || 0)
        }
      end
    )
  end

  defp add_money(total, nil), do: total
  defp add_money(nil, amount), do: Decimal.new(to_string(amount))
  defp add_money(total, amount), do: Decimal.add(total, Decimal.new(to_string(amount)))
  defp telemetry_title("anthropic"), do: "Claude Code telemetry (~/.claude/settings.json)"
  defp telemetry_title(_dialect), do: "Telemetry configuration"
  defp role_label(role), do: role |> String.replace("_", " ") |> String.capitalize()
end
