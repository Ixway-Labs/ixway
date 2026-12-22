defmodule IxwayWeb.MCPChangesLive do
  @moduledoc """
  Settings › MCP Changes (ADR-0281 decision 5): the plans a person's coding
  harness proposed through the control MCP, and the page where the person
  approves or rejects each one.

  ## Who sees what

  - Any signed-in person may open the page (`IxwayWeb.AccessPolicy`), and the
    list shows only their own plans. The sidebar offers it beside Setup.
  - A plan's page shows its holder everything and lets them decide it. A
    person whose role holds `operator_manage` may open another person's
    *applied* plan read-only, from the change log's "via MCP plan" link
    (`Ixway.Admin.Plans.read/2`). Any other plan reads as not found.

  ## Approving

  - Approve, reject and rebuild check the holder and, for approve, fresh
    assurance in `Ixway.Admin.Plans`. The page shows a lapsed sign-in before
    the person tries, with a sign-in link that returns to the plan.
  - A Tier 2 plan needs an explicit confirmation before Approve enables.
  - `Plans.approve/3` runs its own checked command here, because the event is
    not wrapped in one. Its one-time reveals reach the page through
    `Ixway.Commands.after_commit/1`, so if a caller ever encloses the event
    in a command, a reveal still shows only once that command has committed.
  - Reveals live only in this process's assigns. Done, any navigation or a
    reload clears them, and they are never stored.
  """
  use IxwayWeb, :live_view

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Admin.{Plan, Plans}
  alias IxwayWeb.{AccessPolicy, TimeText}
  alias IxwayWeb.Configure.ChangeLog

  @index "/configure/mcp-changes"

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "MCP Changes",
       assured?: Access.assured?(Access.current(socket.assigns.current_scope)),
       plans: [],
       plan: nil,
       role: nil,
       missing?: false,
       check: nil,
       changes: [],
       confirmed?: false,
       reveals: nil,
       just_decided?: false
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket |> assign(reveals: nil, confirmed?: false, just_decided?: false) |> load(params)}
  end

  defp load(socket, %{"plan_id" => id}) do
    scope = socket.assigns.current_scope

    case Plans.read(scope, id) do
      {:ok, plan, role} ->
        plan = Repo.preload(plan, [:token, :decided_by])

        assign(socket,
          page_title: plan.title,
          plan: plan,
          role: role,
          missing?: false,
          check: check(scope, plan, role),
          changes: if(plan.status == "applied", do: ChangeLog.for_plan(plan.id), else: [])
        )

      {:error, :not_found} ->
        assign(socket, page_title: "MCP Changes", plan: nil, role: nil, missing?: true)
    end
  end

  defp load(socket, _params) do
    plans =
      socket.assigns.current_scope
      |> Plans.list(limit: 200)
      |> Repo.preload(:token)
      |> Enum.map(&row/1)

    assign(socket, page_title: "MCP Changes", plans: plans, plan: nil, missing?: false)
  end

  defp check(scope, %Plan{status: "proposed"} = plan, :holder), do: Plans.check(scope, plan)
  defp check(_scope, _plan, _role), do: nil

  defp row(plan) do
    %{
      id: plan.id,
      status: status_word(plan),
      tier: tier_word(plan.tier),
      title: plan.title,
      proposed_by: proposed_by(plan),
      created: plan.inserted_at,
      expires: if(plan.status == "proposed", do: plan.expires_at)
    }
  end

  # ── Events ───────────────────────────────────────────────────────────────

  @impl true
  def handle_event("confirm", params, socket),
    do: {:noreply, assign(socket, :confirmed?, params["confirm"] == "true")}

  def handle_event("approve", _params, %{assigns: %{plan: %Plan{} = plan}} = socket) do
    cond do
      socket.assigns.role != :holder ->
        {:noreply, put_flash(socket, :error, approve_error(:not_found))}

      plan.tier >= 2 and not socket.assigns.confirmed? ->
        {:noreply,
         put_flash(socket, :error, "Confirm that you reviewed where this plan sends traffic.")}

      true ->
        approve(socket, plan)
    end
  end

  def handle_event("reject", _params, %{assigns: %{plan: %Plan{} = plan, role: :holder}} = socket) do
    case Plans.reject(socket.assigns.current_scope, plan.id) do
      {:ok, _rejected} ->
        {:noreply,
         socket
         |> put_flash(:info, "Plan rejected. Nothing was changed.")
         |> assign(:just_decided?, true)
         |> load(%{"plan_id" => plan.id})}

      {:error, :decided} ->
        {:noreply,
         socket
         |> put_flash(:error, approve_error(:decided))
         |> load(%{"plan_id" => plan.id})}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, approve_error(:not_found))}
    end
  end

  def handle_event(
        "rebuild",
        _params,
        %{assigns: %{plan: %Plan{} = plan, role: :holder}} = socket
      ) do
    case Plans.rebuild(socket.assigns.current_scope, plan.id) do
      {:ok, rebuilt} ->
        {:noreply,
         socket
         |> put_flash(:info, "Rebuilt against the current state. Review it again.")
         |> push_patch(to: plan_path(rebuilt.id))}

      {:error, message} ->
        {:noreply, socket |> put_flash(:error, message) |> load(%{"plan_id" => plan.id})}
    end
  end

  def handle_event("dismiss_reveals", _params, socket),
    do: {:noreply, assign(socket, :reveals, nil)}

  def handle_event(_event, _params, socket),
    do: {:noreply, put_flash(socket, :error, approve_error(:not_found))}

  defp approve(socket, plan) do
    scope = socket.assigns.current_scope
    page = self()

    case Plans.approve(scope, plan.id, plan.digest, public_url: IxwayWeb.Endpoint.url()) do
      {:ok, applied, reveals} ->
        # Delivered only once the plan has committed (see the moduledoc).
        Commands.after_commit(fn -> send(page, {:plan_applied, applied.id, reveals}) end)
        {:noreply, socket}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, approve_error(reason))
         |> assign(:just_decided?, true)
         |> load(%{"plan_id" => plan.id})}
    end
  end

  @impl true
  def handle_info({:plan_applied, id, reveals}, %{assigns: %{plan: %Plan{id: id}}} = socket) do
    {:noreply,
     socket
     |> load(%{"plan_id" => id})
     |> assign(reveals: if(reveals == [], do: nil, else: reveals), just_decided?: true)
     |> put_flash(:info, "Plan applied.")}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @doc "The sentence the page shows for each reason `Ixway.Admin.Plans.approve/3` refuses."
  @spec approve_error(reason :: Plans.approve_error()) :: String.t()
  def approve_error(:not_found),
    do: "This plan was not found. Only the person it belongs to can decide it."

  def approve_error(:forbidden), do: "Your current permissions cannot apply this plan."

  def approve_error(:not_assured),
    do: "Approving needs a recent sign-in. Sign in again and you will come back to this plan."

  def approve_error(:expired),
    do: "This plan expired before it was approved. Rebuild it to review it again."

  def approve_error(:decided), do: "This plan was already approved, rejected or closed."

  def approve_error(:token_inactive),
    do: "The MCP token that proposed this plan was revoked or changed. Nothing was applied."

  def approve_error(:stale),
    do:
      "What this plan changes has changed since it was proposed. Nothing was applied. Rebuild it to review the current state."

  def approve_error({:failed, 0, message}), do: "Nothing was applied: #{message}"

  def approve_error({:failed, index, message}),
    do: "Nothing was applied. Operation #{index} was refused: #{message}"

  # ── Presentation ─────────────────────────────────────────────────────────

  defp plan_path(id), do: @index <> "/" <> id

  defp status_word(%Plan{status: "proposed"}), do: "Waiting for you"
  defp status_word(%Plan{status: "applied"}), do: "Applied"

  defp status_word(%Plan{status: "rejected", outcome: %{"reason" => "withdrawn"}}),
    do: "Withdrawn by its token"

  defp status_word(%Plan{status: "rejected"}), do: "Rejected"
  defp status_word(%Plan{status: "expired"}), do: "Expired"

  defp status_word(%Plan{status: "failed", outcome: %{"reason" => "stale"}}),
    do: "Failed · drifted"

  defp status_word(%Plan{status: "failed"}), do: "Failed"

  defp tier_word(2), do: "Tier 2 · needs careful approval"
  defp tier_word(_tier), do: "Tier 1 · routine"

  defp proposed_by(%Plan{token: %{name: name}, client: client}) when is_binary(client),
    do: "#{name} · #{client}"

  defp proposed_by(%Plan{token: %{name: name}}), do: name
  defp proposed_by(_plan), do: "an MCP token"

  # The decided plan's banner: what happened and, for its holder, what next.
  defp outcome(%Plan{status: "proposed"}, _count, _agent), do: nil

  defp outcome(%Plan{status: "applied"}, count, agent),
    do: %{
      title: "Applied · your changes are live",
      detail: applied_text(count),
      next:
        "Go back to your agent (#{agent}) and tell it the plan is approved. " <>
          "It can read this outcome itself with get_plan.",
      tone: "border-success/40 bg-success/5"
    }

  defp outcome(%Plan{status: "rejected"}, _count, agent),
    do: %{
      title: "Rejected",
      detail: "Nothing was changed.",
      next: "Tell your agent (#{agent}) you rejected this plan. It can propose a new one.",
      tone: "border-base-300 bg-base-100"
    }

  defp outcome(%Plan{} = plan, _count, agent),
    do: %{
      title: if(plan.status == "expired", do: "Expired", else: "Not applied"),
      detail: failure_text(plan),
      next:
        "Nothing was changed. Rebuild it below to review the current state, " <>
          "or ask your agent (#{agent}) to plan again.",
      tone: "border-warning/40 bg-warning/5"
    }

  defp failure_text(%Plan{status: "expired"}),
    do: "Expired before anyone approved it. Nothing was changed."

  defp failure_text(%Plan{status: "failed", outcome: %{"reason" => "stale"}}),
    do: "Not applied: what it changes had changed since it was proposed."

  defp failure_text(%Plan{outcome: %{"index" => index, "message" => message}})
       when is_integer(index) and index > 0,
       do: "Not applied. Operation #{index} was refused: #{message}"

  defp failure_text(%Plan{outcome: %{"message" => message}}) when is_binary(message),
    do: "Not applied: #{message}"

  defp failure_text(_plan), do: "Not applied."

  defp decided_text(%Plan{decided_at: %DateTime{} = at, status: status} = plan, role)
       when status in ~w(applied rejected) do
    verb = if status == "applied", do: "Approved", else: "Rejected"
    %{by: "#{verb} by #{decided_by(plan, role)}", at: at}
  end

  defp decided_text(_plan, _role), do: nil

  defp results(%Plan{status: "applied", outcome: %{"results" => results}}) when is_list(results),
    do: results

  defp results(_plan), do: []

  defp rebuildable?(%Plan{status: status}, _check) when status in ~w(failed expired), do: true
  defp rebuildable?(%Plan{status: "proposed"}, check), do: check != :current
  defp rebuildable?(_plan, _check), do: false

  defp operations(%Plan{operations: operations}, scope) do
    operations
    |> Enum.with_index(1)
    |> Enum.map(fn {%{"description" => description} = operation, index} ->
      description = if is_map(description), do: description, else: %{}

      %{
        index: index,
        kind: operation["kind"],
        link: operation |> operation_place() |> ChangeLog.place_link(scope),
        label: text(description["label"]) || operation["kind"],
        target: text(description["target"]) || "—",
        before: text(description["before"]) || "—",
        after: text(description["after"]) || "—",
        consequences: texts(description["consequences"]),
        egress: texts(description["egress"])
      }
    end)
  end

  # The page that shows what an operation changed.
  @operation_places %{
    "prices.override" => {"pricing", "prices", "pricing-overrides"},
    "prices.seed" => {"pricing", "prices", nil},
    "routing.policy.default" => {"routing", "policy", nil},
    "routing.profile.put" => {"routing", "profiles", nil},
    "project.create" => {"access", "projects", nil},
    "project.models.add" => {"access", "projects", nil},
    "labeling.configure" => {"intelligence", "labeling", nil},
    "mail.configure" => {"instance", "integrations", nil},
    "change.restore" => {"instance", "topology", nil}
  }

  defp operation_place(%{"kind" => kind}) when kind in ~w(key.create harness.bundle.create),
    do: :keys

  defp operation_place(%{"kind" => "setting.change", "params" => %{"key" => key}})
       when is_binary(key),
       do: ChangeLog.setting_place(key)

  defp operation_place(%{"kind" => kind, "params" => params})
       when kind in ~w(provider.add provider.update models.enable backend.lifecycle) do
    id = params["backend"] || params["id"]

    case is_binary(id) && Ixway.Gateway.Registry.backend(id) do
      {:ok, backend} ->
        %{
          area: "providers",
          tab: IxwayWeb.Configure.provider_tab(backend),
          anchor: "connection-#{URI.encode(id, &URI.char_unreserved?/1)}"
        }

      _ ->
        %{area: "providers", tab: "cloud", anchor: nil}
    end
  end

  defp operation_place(%{"kind" => kind}) do
    case Map.fetch(@operation_places, kind) do
      {:ok, {area, tab, anchor}} -> %{area: area, tab: tab, anchor: anchor}
      :error -> nil
    end
  end

  # Each applied operation beside the result it reported, in plan order.
  defp outcome_rows(operations, results) do
    results
    |> Enum.with_index(1)
    |> Enum.map(fn {result, index} ->
      operation = Enum.at(operations, index - 1)

      %{
        index: index,
        label: if(operation, do: operation.label, else: "—"),
        result: result,
        link: operation && operation.link
      }
    end)
  end

  defp pages(operations, changes) do
    (Enum.map(operations, & &1.link) ++ Enum.map(changes, & &1.link))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.path)
  end

  defp applied_text(1), do: "Its one operation took effect."
  defp applied_text(count), do: "All #{count} operations took effect."

  defp decided_by(%Plan{decided_by: %{email: email}}, :reader), do: email
  defp decided_by(_plan, _role), do: "you"

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp texts(values) when is_list(values), do: Enum.filter(values, &(is_binary(&1) and &1 != ""))
  defp texts(_values), do: []

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:cfg_mcp_changes}
      from={assigns[:nav_from]}
    >
      <%= cond do %>
        <% @plan -> %>
          <.detail
            plan={@plan}
            role={@role}
            check={@check}
            changes={@changes}
            confirmed?={@confirmed?}
            reveals={@reveals}
            assured?={@assured?}
            auth_path={
              AccessPolicy.authentication_path(
                @current_scope,
                plan_path(@plan.id)
              )
            }
            scope={@current_scope}
            just_decided?={@just_decided?}
          />
        <% @missing? -> %>
          <.page_heading title="MCP Changes" />
          <.panel id="mcp-plan-missing" title="Plan not found">
            <p class="ix-panel-body text-sm">
              This plan does not exist, or it belongs to someone else.
            </p>
            <.link navigate="/configure/mcp-changes" class="link mt-2 inline-block">
              Your MCP Changes
            </.link>
          </.panel>
        <% true -> %>
          <.index plans={@plans} />
      <% end %>
    </Layouts.app>
    """
  end

  attr :plans, :list, required: true

  defp index(assigns) do
    ~H"""
    <.page_heading title="MCP Changes" scope={"#{length(@plans)} plans"}>
      <:info label="About MCP Changes">
        A coding harness with an MCP token can propose configuration changes as a plan.
        Nothing changes until you approve the plan here, with a recent sign-in.
        A plan expires an hour after it is proposed.
      </:info>
    </.page_heading>

    <.panel id="mcp-plans" title="Plans">
      <.empty_state
        :if={@plans == []}
        id="mcp-plans-empty"
        title="No proposed changes yet"
        reason={:none_yet}
      >
        <:action>
          <.link navigate="/me/keys?type=mcp" class="link">Create an MCP token for your harness</.link>
        </:action>
      </.empty_state>
      <.live_component
        :if={@plans != []}
        module={IxwayWeb.DataTable}
        id="mcp-plans-table"
        rows={@plans}
        row_id={& &1.id}
        row_drill={&plan_path(&1.id)}
        sort={{:created, :desc}}
      >
        <:col :let={row} label="Plan" sort={:title}>{row.title}</:col>
        <:col :let={row} label="Status" sort={:status}>{row.status}</:col>
        <:col :let={row} label="Tier" sort={:tier}>{row.tier}</:col>
        <:col :let={row} label="Proposed by" sort={:proposed_by}>{row.proposed_by}</:col>
        <:col :let={row} label="Created" sort={:created}>
          {TimeText.display(row.created, :short)}
        </:col>
        <:col :let={row} label="Expires" sort={:expires}>
          {if row.expires, do: TimeText.display(row.expires, :short), else: "—"}
        </:col>
      </.live_component>
    </.panel>
    """
  end

  attr :plan, Plan, required: true
  attr :role, :atom, required: true
  attr :check, :any, required: true
  attr :changes, :list, required: true
  attr :confirmed?, :boolean, required: true
  attr :reveals, :any, required: true
  attr :assured?, :boolean, required: true
  attr :auth_path, :string, required: true
  attr :scope, :any, required: true
  attr :just_decided?, :boolean, required: true

  defp detail(assigns) do
    plan = assigns.plan
    operations = operations(plan, assigns.scope)

    changes =
      Enum.map(
        assigns.changes,
        &Map.put(&1, :link, ChangeLog.place_link(&1.place, assigns.scope))
      )

    results = results(plan)

    assigns =
      assign(assigns,
        operations: operations,
        changes: changes,
        status: status_word(plan),
        tier: tier_word(plan.tier),
        proposed_by: proposed_by(plan),
        outcome: outcome(plan, length(results), proposed_by(plan)),
        decided: decided_text(plan, assigns.role),
        outcome_rows: outcome_rows(operations, results),
        pages: if(plan.status == "applied", do: pages(operations, changes), else: []),
        decidable?: assigns.role == :holder and plan.status == "proposed",
        rebuildable?: assigns.role == :holder and rebuildable?(plan, assigns.check),
        egress: operations |> Enum.flat_map(& &1.egress) |> Enum.uniq()
      )

    ~H"""
    <.page_heading
      title={@plan.title}
      scope={"Proposed by #{@proposed_by}"}
    >
      <:info label="About this plan">
        Your harness proposed these changes with its MCP token. Approving applies every
        operation, or none if any is refused.
      </:info>
      <:aside>
        <span id="mcp-plan-status" class="badge badge-outline badge-sm">{@status}</span>
        <span id="mcp-plan-tier" class={["badge badge-sm", @plan.tier >= 2 && "badge-warning"]}>
          {@tier}
        </span>
        <span
          :if={@plan.status == "proposed"}
          id="mcp-plan-expiry"
          class="badge badge-ghost badge-sm"
        >
          Expires {TimeText.display(@plan.expires_at, :short)}
        </span>
      </:aside>
    </.page_heading>

    <div class="space-y-4">
      <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1 text-sm">
        <.link navigate="/configure/mcp-changes" class="link">← All MCP Changes</.link>
        <span id="mcp-plan-proposed" class="text-xs text-base-content/60">
          Proposed {TimeText.display(@plan.inserted_at, :short)}
        </span>
      </div>

      <p :if={@role == :reader} id="mcp-plan-read-only" class="text-sm text-muted">
        Read-only: this plan belongs to another person.
      </p>

      <section
        :if={@outcome}
        id="mcp-plan-outcome"
        phx-hook={@just_decided? && "CredentialReceipt"}
        role="status"
        aria-labelledby="mcp-plan-outcome-title"
        class={["rounded-box border p-4 text-sm", @outcome.tone]}
      >
        <h2
          id="mcp-plan-outcome-title"
          tabindex="-1"
          data-credential-heading
          class="scroll-mt-24 text-base font-semibold"
        >
          {@outcome.title}
        </h2>
        <p :if={@outcome.detail} id="mcp-plan-outcome-detail" class="mt-1">{@outcome.detail}</p>
        <p :if={@decided} id="mcp-plan-decided" class="mt-1 text-xs text-base-content/70">
          {@decided.by} · {TimeText.display(@decided.at, :short)}
        </p>
        <p :if={@role == :holder and @outcome.next} id="mcp-plan-next" class="mt-3 font-medium">
          {@outcome.next}
        </p>
        <div
          :if={@pages != []}
          id="mcp-plan-pages"
          class="mt-3 flex flex-wrap items-center gap-2"
        >
          <span class="text-xs text-base-content/70">See the changes in</span>
          <.link
            :for={page <- @pages}
            navigate={page.path}
            class="btn btn-outline btn-xs"
          >
            {page.label} →
          </.link>
        </div>
      </section>

      <section
        :if={@reveals}
        id="mcp-plan-reveals"
        class="rounded-box border border-primary/30 bg-primary/5 p-4"
      >
        <div
          id={"mcp-plan-receipt-#{@plan.id}"}
          phx-hook="CredentialReceipt"
          role="region"
          aria-labelledby="mcp-plan-reveals-title"
          class="space-y-3"
        >
          <div class="flex flex-wrap items-start justify-between gap-3">
            <div class="min-w-0">
              <h2
                id="mcp-plan-reveals-title"
                tabindex="-1"
                data-credential-heading
                class="scroll-mt-24 text-sm font-semibold"
              >
                Copy these now
              </h2>
              <p class="mt-1 text-xs text-base-content/70">
                Each is shown once, here only. Your harness never receives it.
              </p>
            </div>
            <.button
              id="mcp-plan-dismiss-reveals"
              type="button"
              class="btn btn-ghost btn-sm"
              phx-click="dismiss_reveals"
            >Done</.button>
          </div>
          <div :for={{reveal, index} <- Enum.with_index(@reveals, 1)} class="space-y-1">
            <p id={"mcp-plan-reveal-#{index}-label"} class="text-xs font-medium">{reveal.label}</p>
            <.copy_block
              id={"mcp-plan-reveal-#{index}"}
              secret
              value={reveal.value}
              label={reveal.label}
              wrap
            />
          </div>
        </div>
      </section>

      <.panel :if={@outcome_rows != []} id="mcp-plan-results" title="Outcome">
        <div class="ix-scroll-x overflow-x-auto">
          <%!-- sort: none — results follow the plan's order; the order is the plan --%>
          <table id="mcp-plan-results-table" class="table table-sm">
            <thead>
              <tr>
                <th scope="col">#</th>
                <th scope="col">Change</th>
                <th scope="col">Result</th>
                <th scope="col">Location</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @outcome_rows} id={"mcp-plan-result-#{row.index}"}>
                <td class="is-num">{row.index}</td>
                <td class="whitespace-nowrap">{row.label}</td>
                <td class="break-words">{row.result}</td>
                <td class="whitespace-nowrap">
                  <.link :if={row.link} navigate={row.link.path} class="link">
                    {row.link.label}
                  </.link>
                  <span :if={!row.link} class="text-muted">—</span>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <.panel
        :if={@plan.status == "applied"}
        id="mcp-plan-changes"
        title="Plan changes"
        subtitle="Every change-log row this plan wrote"
      >
        <p :if={@changes == []} class="ix-panel-body text-sm text-muted">
          No change-log rows name this plan.
        </p>
        <%!-- The change log's order, oldest first, is the default. --%>
        <.live_component
          :if={@changes != []}
          module={IxwayWeb.DataTable}
          id="mcp-plan-changes-table"
          rows={@changes}
          row_id={& &1.id}
          sort={{:inserted_at, :asc}}
        >
          <:col :let={change} label="Type" sort={:type}>{change.type}</:col>
          <:col :let={change} label="Subject" sort={:subject}>
            <span class="break-words">{change.subject || "—"}</span>
          </:col>
          <:col :let={change} label="Change" sort={:values}>
            <span class="break-words">{change.values}</span>
          </:col>
          <:col :let={change} label="Time" sort={:inserted_at}>
            <span class="whitespace-nowrap text-xs text-muted">
              {TimeText.display(change.inserted_at, :short)}
            </span>
          </:col>
          <:col :let={change} label="Location">
            <.link :if={change.link} navigate={change.link.path} class="link">
              {change.link.label}
            </.link>
            <span :if={!change.link} class="text-muted">—</span>
          </:col>
        </.live_component>
      </.panel>

      <div
        :if={@decidable? and @check == :stale}
        id="mcp-plan-drift"
        class="rounded-box border border-warning/40 bg-warning/5 p-4 text-sm"
        role="alert"
      >
        <p>
          What this plan changes has changed since it was proposed. Approving would apply nothing.
          Rebuild it to review the current state.
        </p>
      </div>
      <div
        :if={@decidable? and match?({:error, _}, @check)}
        id="mcp-plan-drift"
        class="rounded-box border border-warning/40 bg-warning/5 p-4 text-sm"
        role="alert"
      >
        This plan can no longer be applied as proposed: {elem(@check, 1)}
      </div>

      <.panel
        id="mcp-plan-operations"
        title={if @plan.status == "proposed", do: "What This Plan Does", else: "What Was Proposed"}
      >
        <div
          :if={@egress != []}
          id="mcp-plan-egress"
          class="mb-3 rounded-box border border-warning/40 bg-warning/5 p-3 text-sm"
        >
          <p :for={host <- @egress} class="font-medium">
            Sends traffic to <code>{host}</code>
          </p>
        </div>
        <div class="ix-scroll-x overflow-x-auto">
          <%!-- sort: none — operations apply in this order; the order is the plan --%>
          <%!-- drill: none — an operation is not a stored entity; its target may not exist yet --%>
          <table id="mcp-plan-operations-table" class="table table-sm">
            <thead>
              <tr>
                <th scope="col">#</th>
                <th scope="col">Change</th>
                <th scope="col">Target</th>
                <th scope="col">Before → after</th>
                <th scope="col">Consequences</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={op <- @operations} id={"mcp-plan-op-#{op.index}"}>
                <td class="is-num">{op.index}</td>
                <td>{op.label}</td>
                <td class="break-words">{op.target}</td>
                <td class="break-words">{op.before} → {op.after}</td>
                <td>
                  <ul class="space-y-1">
                    <li :for={consequence <- op.consequences}>{consequence}</li>
                    <li :for={host <- op.egress} class="font-medium">
                      Sends traffic to <code>{host}</code>
                    </li>
                  </ul>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <div
        :if={@decidable? and not @assured?}
        id="mcp-plan-reauthenticate"
        class="rounded-box border border-info/30 bg-info/5 p-4"
        role="status"
      >
        <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <div>
            <p class="text-sm font-semibold">Approving requires a recent sign-in</p>
            <p class="mt-1 text-sm text-base-content/70">
              You can review or reject this plan now. Sign in again to approve it.
            </p>
          </div>
          <.link id="mcp-plan-sign-in" href={@auth_path} class="btn btn-primary btn-sm shrink-0">
            Sign in again
          </.link>
        </div>
      </div>

      <form
        :if={@decidable? and @plan.tier >= 2}
        id="mcp-plan-confirm"
        phx-change="confirm"
        class="text-sm"
      >
        <label class="flex items-start gap-2">
          <input type="hidden" name="confirm" value="false" />
          <input
            id="mcp-plan-confirm-box"
            type="checkbox"
            name="confirm"
            value="true"
            checked={@confirmed?}
            class="checkbox checkbox-sm mt-0.5"
          />
          <span :if={@egress != []}>I've reviewed where this sends traffic and credentials.</span>
          <span :if={@egress == []}>I've reviewed these changes and what they affect.</span>
        </label>
      </form>

      <div :if={@decidable? or @rebuildable?} class="flex flex-wrap gap-2">
        <.button
          :if={@decidable?}
          id="mcp-plan-approve"
          type="button"
          class="btn btn-primary btn-sm"
          phx-click="approve"
          disabled={not @assured? or (@plan.tier >= 2 and not @confirmed?) or @check != :current}
        >Approve</.button>
        <.button
          :if={@decidable?}
          id="mcp-plan-reject"
          type="button"
          class="btn btn-ghost btn-sm"
          phx-click="reject"
          data-confirm="Reject this plan? The harness would have to propose it again."
        >Reject</.button>
        <.button
          :if={@rebuildable?}
          id="mcp-plan-rebuild"
          type="button"
          class="btn btn-outline btn-sm"
          phx-click="rebuild"
        >Rebuild</.button>
      </div>
    </div>
    """
  end
end
