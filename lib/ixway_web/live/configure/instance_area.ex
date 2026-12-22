defmodule IxwayWeb.Configure.InstanceArea do
  @moduledoc """
  Settings › Instance: system limits, operations, integrations, and the
  topology with its change log.

  Keys and the credential vault moved to Access › Credentials and Access ›
  Secrets (`IxwayWeb.Configure.AccessCredentials`), and the sign-in policy to
  Access › Security (`IxwayWeb.Configure.AccessSignin`); an old Instance
  address for either opens it there.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ixway.Operability.IntegrationChecks
  alias Ixway.Operator.Operations
  alias IxwayWeb.Configure.{ChangeLog, Save, SettingRow}
  alias IxwayWeb.TimeText

  @behaviour IxwayWeb.Configure.Area

  @impl true
  def tab(%{tab: "operations"} = assigns) do
    ~H"""
    <.panel
      title="Operations"
      subtitle="Allowlisted maintenance jobs"
    >
      <:info label="About operations">
        Allowlisted maintenance jobs with confirmations and durable results.
      </:info>
      <div id="operation-catalog" class="divide-y divide-base-300">
        <details
          :for={operation <- @operation_definitions}
          id={"operation-card-#{operation.kind}"}
          class="group/operation"
        >
          <summary class="flex cursor-pointer items-center gap-3 px-4 py-3 hover:bg-base-200 focus-visible:outline-primary">
            <.icon
              name="hero-chevron-right"
              class="size-4 shrink-0 transition-transform group-open/operation:rotate-90 motion-reduce:transition-none"
            />
            <span class="min-w-0 flex-1">
              <span class="block text-sm font-medium">{operation.title}</span>
              <span class="block truncate text-xs text-base-content/60">
                {operation.description}
              </span>
            </span>
            <span :if={operation.managed_locked} class="ix-tag">Managed by deployment</span>
            <span class={operation_risk_class(operation.risk)}>{operation.risk}</span>
          </summary>
          <form
            id={"operation-#{operation.kind}"}
            phx-submit="run_operation"
            class="border-t border-base-300 bg-base-200/25 px-4 py-3"
          >
            <input type="hidden" name="operation[kind]" value={operation.kind} />
            <input
              :if={operation.risk in [:spend, :mutation, :network]}
              type="hidden"
              name="operation[confirmation]"
              value={operation.kind}
            />
            <div class="flex flex-wrap items-end gap-3">
              <label :if={operation_field?(operation, :limit)} class="form-control w-28">
                <span class="label-text text-xs">Limit</span>
                <input
                  name="operation[limit]"
                  type="number"
                  min="1"
                  class="input input-bordered input-sm"
                />
              </label>
              <label :if={operation_field?(operation, :scope)} class="form-control w-36">
                <span class="label-text text-xs">Scope</span>
                <IxwayWeb.CoreComponents.native_picker
                  id={"operation-#{operation.kind}-scope"}
                  name="operation[scope]"
                  class="select select-bordered select-sm"
                >
                  <option value="undelivered">undelivered</option>
                  <option value="stale">stale</option>
                  <option value="since">since</option>
                  <option value="session">session</option>
                  <option value="request">request</option>
                </IxwayWeb.CoreComponents.native_picker>
              </label>
              <label
                :if={operation_field?(operation, :value)}
                class="form-control min-w-44 flex-1"
              >
                <span class="label-text text-xs">Scope value</span>
                <input
                  name="operation[value]"
                  class="input input-bordered input-sm"
                  placeholder="required for since/session/request"
                />
              </label>
              <label
                :if={operation_field?(operation, :since)}
                class="form-control min-w-44 flex-1"
              >
                <span class="label-text text-xs">Since (optional)</span>
                <input
                  name="operation[since]"
                  class="input input-bordered input-sm"
                  placeholder="YYYY-MM-DD"
                />
              </label>
              <label
                :if={operation_field?(operation, :chain_id)}
                class="form-control min-w-36 flex-1"
              >
                <span class="label-text text-xs">Chain id</span>
                <input name="operation[chain_id]" class="input input-bordered input-sm" />
              </label>
              <label
                :if={operation_field?(operation, :sessions)}
                class="label cursor-pointer gap-2"
              >
                <input
                  name="operation[sessions]"
                  value="true"
                  type="checkbox"
                  class="checkbox checkbox-sm"
                />
                <span class="label-text text-xs">session tier</span>
              </label>
              <label
                :if={operation_field?(operation, :cluster)}
                class="label cursor-pointer gap-2"
              >
                <input
                  name="operation[cluster]"
                  value="true"
                  type="checkbox"
                  class="checkbox checkbox-sm"
                />
                <span class="label-text text-xs">cluster after</span>
              </label>
              <label
                :if={operation_field?(operation, :dry_run)}
                class="label cursor-pointer gap-2"
              >
                <input
                  name="operation[dry_run]"
                  value="true"
                  type="checkbox"
                  checked
                  class="checkbox checkbox-sm"
                />
                <span class="label-text text-xs">dry run</span>
              </label>
              <button
                class="btn btn-sm"
                data-confirm={operation_confirmation(operation)}
                disabled={!@can_manage_configuration or operation.managed_locked}
              >
                Queue
              </button>
            </div>
          </form>
        </details>
      </div>

      <div id="operation-history" class="border-t border-base-300">
        <%!-- drill: none — an operation run is its own record; nothing on the dashboard partitions by it --%>
        <p :if={@operations == []} id="operation-history-empty" class="px-4 py-3 text-base-content/60">
          No operations yet.
        </p>
        <.live_component
          :if={@operations != []}
          module={IxwayWeb.DataTable}
          id="operation-history-table"
          rows={@operations}
          row_id={& &1.id}
        >
          <:col :let={operation} label="Requested" sort={:inserted_at} class="font-mono text-xs">
            <span id={"operation-run-#{operation.id}"}>{format_at(operation.inserted_at)}</span>
          </:col>
          <:col :let={operation} label="Operation" sort={:kind} class="font-mono text-xs">
            {operation.kind}
          </:col>
          <:col :let={operation} label="Status" sort={:status}>
            <.status_badge status={operation.status} kind={:job} />
          </:col>
          <:col :let={operation} label="Result" width={360} class="text-xs">
            <code :if={operation.result} title={Jason.encode!(operation.result)}>
              {Jason.encode!(operation.result)}
            </code>
            <span :if={operation.error_code} class="text-error">{operation.error_code}</span>
            <span
              :if={is_nil(operation.result) and is_nil(operation.error_code)}
              class="text-base-content/40"
            >—</span>
          </:col>
          <:col :let={operation} label="Cancel" align="right" width={96}>
            <button
              :if={operation.status == "queued"}
              id={"operation-run-#{operation.id}-cancel"}
              phx-click="cancel_operation"
              disabled={!@can_manage_configuration}
              phx-value-id={operation.id}
              class="btn btn-ghost btn-xs"
            >Cancel</button>
          </:col>
        </.live_component>
      </div>
    </.panel>
    """
  end

  def tab(%{tab: "integrations"} = assigns) do
    ~H"""
    <.rows area={@area} tab={@tab} page_rows={@page_rows} scope={@current_scope} />
    <div :if={@integrations} id="integration-checks" class="space-y-5">
      <.panel title="Account mail">
        <div id="integration-mail" class="space-y-2 px-4 py-3">
          <%= case @integrations.mail_adapter do %>
            <% "log" -> %>
              <p>
                Account mail stays in the private operator mailbox.
                <.link href={Ixway.Docs.url("instance#mail")} class="link">Mailbox instructions</.link>
              </p>
            <% adapter when adapter in ["local", "test"] -> %>
              <p>
                The {adapter} adapter captures mail locally. Select an external provider to test delivery.
              </p>
            <% _provider -> %>
              <p>
                Send a test to your own verified account address using the saved mail configuration.
              </p>
              <button
                id="test-account-mail"
                type="button"
                phx-click="test_account_mail"
                class="btn btn-sm"
              >
                Send test email
              </button>
          <% end %>
          <p :if={@mail_probe} id="mail-probe-result" role="status">{probe_message(@mail_probe)}</p>
        </div>
      </.panel>
      <.panel title="Threshold webhook deliveries">
        <div id="webhook-deliveries" class="space-y-3 px-4 py-3">
          <p>Recent budget and rate alerts. A receiver's HTTP success confirms acceptance.</p>
          <button
            id="refresh-webhook-deliveries"
            type="button"
            phx-click="refresh_webhook_deliveries"
            class="btn btn-sm"
          >
            Refresh deliveries
          </button>
          <p :if={@integrations.receipts == []}>No delivery receipts yet.</p>
          <ul :if={@integrations.receipts != []} class="divide-y divide-base-300">
            <li :for={row <- @integrations.receipts} id={"webhook-receipt-#{row.id}"} class="py-2">
              <p class="font-medium">{row.endpoint} · {row.kind}</p>
              <p>
                Created {format_at(row.at)} · {receipt_status(row)}
                <span :if={row.accepted_at}>{format_at(row.accepted_at)}</span>
                · Attempts: {delimit(row.attempts)}
              </p>
              <p :if={row.last_failure}>Last attempt: {row.last_failure}</p>
              <code class="break-all text-xs">{row.id}</code>
            </li>
          </ul>
          <div :if={@integrations.endpoints != []} class="space-y-2">
            <p>Send a synthetic event to a configured receiver. It carries no key or usage data.</p>
            <button
              :for={endpoint <- @integrations.endpoints}
              id={"test-webhook-#{endpoint.id}"}
              class="btn btn-sm"
              type="button"
              phx-click="test_webhook"
              phx-value-id={endpoint.id}
            >Test {endpoint.name}</button>
          </div>
          <p :if={@webhook_probe} id="webhook-probe-result" role="status">
            {probe_message(@webhook_probe)}
          </p>
        </div>
      </.panel>
    </div>
    """
  end

  def tab(%{tab: "topology"} = assigns) do
    ~H"""
    <.rows area={@area} tab={@tab} page_rows={@page_rows} scope={@current_scope} />

    <ChangeLog.activity setting_history={@setting_history} secret_history={@secret_history} />

    <details
      :if={!Ixway.ManagedPolicy.customer_settings_only?()}
      class="rounded-box border border-base-300 bg-base-100"
      id="bootstrap-notice"
    >
      <summary class="cursor-pointer px-4 py-2 text-sm text-base-content/60">
        <.icon name="hero-lock-closed" class="mr-1 inline size-4" /> Deployment-owned prerequisites
      </summary>
      <div class="border-t border-base-300 px-4 py-3 text-xs text-base-content/60">
        Database and network bootstrap, Erlang distribution, release signing, encryption roots,
        compiled extensions, and evidence-gated artifacts remain deployment inputs.
      </div>
    </details>
    """
  end

  def tab(assigns) do
    ~H"""
    <.rows area={@area} tab={@tab} page_rows={@page_rows} scope={@current_scope} />
    """
  end

  attr :area, :string, required: true
  attr :tab, :string, required: true
  attr :page_rows, :list, required: true
  attr :scope, :any, required: true

  # ADR-0252 decision 2: one interface, two lenses. On a standalone
  # installation the deployment tuning a managed host would own and hide
  # (`Ixway.ManagedPolicy.presentation/1` is `:hidden`) sits under Expert; on
  # a managed one those rows are absent already, so Expert is too.
  defp rows(assigns) do
    {expert, regular} = split_expert(assigns.page_rows)
    assigns = assign(assigns, expert: expert, regular: regular)

    ~H"""
    <SettingRow.page :if={@regular != []} area={@area} tab={@tab} groups={@regular} scope={@scope} />

    <details :if={@expert != []} id={"instance-expert-#{@tab}"} class="ix-group">
      <summary>
        <span class="ix-group-title">Expert: Deployment Tuning</span>
        <span class="ix-tag whitespace-nowrap">{expert_count(@expert)} settings</span>
      </summary>
      <p class="px-4 py-3 text-sm text-base-content/70">
        Queues, pools, batching and job concurrency. A hosted installation's host owns these.
        <.link href={Ixway.Docs.url("instance#expert")} target="_blank" class="link">What Expert holds</.link>
      </p>
      <div class="px-3 pb-3">
        <SettingRow.groups
          id={"instance-expert-controls-#{@tab}"}
          area={@area}
          groups={@expert}
          scope={@scope}
        />
      </div>
    </details>
    """
  end

  defp split_expert(groups) do
    split =
      for {group, settings} <- groups do
        {hidden, shown} =
          Enum.split_with(settings, &(Ixway.ManagedPolicy.presentation(&1.key) == :hidden))

        # Expert is itself the disclosure, so its rows are not folded again
        # behind each group's Advanced drawer.
        {{"expert-" <> group, Enum.map(hidden, &Map.put(&1, :advanced, false))}, {group, shown}}
      end

    {for({{_, [_ | _]} = expert, _} <- split, do: expert),
     for({_, {_, [_ | _]} = regular} <- split, do: regular)}
  end

  defp expert_count(groups), do: groups |> Enum.map(&length(elem(&1, 1))) |> Enum.sum()

  @impl true
  def events,
    do:
      ~w(run_operation cancel_operation test_account_mail test_webhook refresh_webhook_deliveries)

  @doc "Loads the caller's integration overview and clears probe results on refusal."
  @spec load_integrations(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load_integrations(socket) do
    case IntegrationChecks.overview(socket.assigns.current_scope) do
      {:ok, page} -> assign(socket, :integrations, page)
      {:error, _} -> assign(socket, integrations: nil, mail_probe: nil, webhook_probe: nil)
    end
  end

  defp receipt_status(%{accepted_at: %DateTime{}}), do: "Receiver accepted at"

  defp receipt_status(%{job_state: "available"}), do: "Queued"
  defp receipt_status(%{job_state: "scheduled"}), do: "Scheduled"
  defp receipt_status(%{job_state: "executing"}), do: "Attempt in progress"
  defp receipt_status(%{job_state: "retryable"}), do: "Retry scheduled"
  defp receipt_status(%{job_state: "discarded"}), do: "Retries exhausted"
  defp receipt_status(%{job_state: "cancelled"}), do: "Delivery cancelled"
  defp receipt_status(_row), do: "No acceptance recorded"

  defp probe_message(:checking), do: "Checking delivery…"

  defp probe_message(:accepted),
    do: "Mail provider accepted the test. Check your inbox to confirm arrival."

  defp probe_message({:ok, %{status: status, endpoint: name, id: id}}) when status in 200..299,
    do: "#{name} accepted the synthetic event (HTTP #{status}, event #{id})."

  defp probe_message({:ok, %{status: status, endpoint: name, id: id}}),
    do: "#{name} returned HTTP #{status} for the synthetic event (#{id})."

  defp probe_message({:error, :rejected}),
    do: "The provider rejected the test. Check the sender and credentials."

  defp probe_message({:error, :unconfirmed}),
    do: "Acceptance could not be confirmed. Check the configuration before testing again."

  defp probe_message({:error, :unverified}),
    do: "Verify your account address before sending a mail test."

  defp probe_message({:error, :rate_limited}), do: "Test limit reached. Try again in 15 minutes."
  defp probe_message({:error, :unknown_endpoint}), do: "This receiver is unavailable."

  defp probe_message({:error, :local_mail}),
    do: "The current mail adapter captures messages locally."

  defp probe_message({:error, :forbidden}), do: "You cannot test this integration."

  @impl true
  def handle_event(
        "refresh_webhook_deliveries",
        _params,
        %{assigns: %{tab: "integrations"}} = socket
      ),
      do: {:noreply, load_integrations(socket)}

  def handle_event("test_account_mail", _params, %{assigns: %{tab: "integrations"}} = socket) do
    schedule_probe(:mail)
    {:noreply, assign(socket, :mail_probe, :checking)}
  end

  def handle_event("test_webhook", %{"id" => id}, %{assigns: %{tab: "integrations"}} = socket) do
    schedule_probe({:webhook, id})
    {:noreply, assign(socket, :webhook_probe, :checking)}
  end

  def handle_event(event, _params, socket)
      when event in ~w(test_account_mail test_webhook refresh_webhook_deliveries),
      do: {:noreply, socket}

  def handle_event(
        "run_operation",
        %{"operation" => %{"kind" => kind} = params},
        socket
      ) do
    case Operations.request(socket.assigns.current_scope, kind, params, "settings_live") do
      {:ok, _operation} ->
        {:noreply,
         socket
         |> put_flash(:info, "Queued #{operation_title(kind)}; progress is recorded below.")
         |> assign(:operations, Operations.list())}

      {:error, :confirmation_required} ->
        {:noreply,
         put_flash(socket, :error, "#{operation_title(kind)} requires explicit confirmation.")}

      {:error, %Ecto.Changeset{errors: [lock_key: _errors]}} ->
        {:noreply,
         put_flash(socket, :error, "An operation in this safety group is already active.")}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not queue #{operation_title(kind)}: #{Save.describe_failure(reason)}."
         )}
    end
  end

  def handle_event("cancel_operation", %{"id" => id}, socket) do
    case Operations.cancel(id) do
      {:ok, _operation} ->
        {:noreply, assign(socket, :operations, Operations.list())}

      {:error, :not_cancellable} ->
        {:noreply, put_flash(socket, :error, "Only queued operations can be cancelled.")}
    end
  end

  defp operation_title(kind) do
    Enum.find_value(Operations.definitions(), "that operation", &(&1.kind == kind && &1.title))
  end

  defp operation_field?(operation, field), do: field in operation.fields

  defp operation_confirmation(%{risk: :read}), do: nil
  defp operation_confirmation(%{risk: :background}), do: nil

  defp operation_confirmation(operation) do
    "Queue #{operation.title}? The authenticated admin is authorizing a #{operation.risk} operation."
  end

  # The browser command owns the authority lock. Dispatch only after its
  # transaction commits, so a slow receiver cannot hold up revocation or lock
  # a database connection. IntegrationChecks reloads authority at dispatch.
  defp schedule_probe(probe) do
    Ixway.Commands.after_commit(fn -> send(self(), {__MODULE__, :probe, probe}) end)
  end

  @doc "Tests account mail or one webhook under the current scope and records the outcome."
  @spec run_probe(target :: :mail | {:webhook, String.t()}, socket :: Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def run_probe(:mail, socket) do
    assign(socket, :mail_probe, IntegrationChecks.test_mail(socket.assigns.current_scope))
  end

  def run_probe({:webhook, id}, socket) do
    assign(
      socket,
      :webhook_probe,
      IntegrationChecks.test_webhook(socket.assigns.current_scope, id)
    )
  end

  defp operation_risk_class(:read), do: "badge badge-ghost badge-sm"
  defp operation_risk_class(:background), do: "badge badge-ghost badge-sm"
  defp operation_risk_class(:network), do: "badge badge-warning badge-sm"
  defp operation_risk_class(:spend), do: "badge badge-warning badge-sm"
  defp operation_risk_class(:mutation), do: "badge badge-error badge-sm"

  defp format_at(nil), do: nil
  defp format_at(%DateTime{} = at), do: TimeText.display(at, :minute)
end
