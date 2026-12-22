defmodule IxwayWeb.Configure.SetupArea do
  @moduledoc """
  Settings › Setup, the page Configure opens on (ADR-0248 decision 7): what
  the gateway still needs to route, price and report.

  A card offering setup from a coding harness through the control MCP
  (ADR-0281), then three panels:

    * **Readiness**, nine rows from `Ixway.Setup.Readiness`, each with a state
      word, what is true now, and a link to the one place that changes it.
      A row shows only when the viewer may open that place, so each viewer
      sees their own part of the gateway.
    * **The path to a first successful request**, computed from the same facts.
    * **Recent changes** from the change log, with Restore.

  Nothing on the page is decided in its template: `load/1` reads the report
  and decides what each viewer may do with it.

  The page writes nothing of its own. Restore is History's checked Restore
  (`IxwayWeb.Configure.Save`) asked for the value a change replaced, and Load
  prices requests the existing `pricing_seed` operation through
  `Ixway.Operator.Operations.request/4`, under that operation's authority.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ixway.{Access, Accounts}
  alias Ixway.Admin.Plans
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.{Operations, Settings}
  alias Ixway.Setup.Readiness
  alias IxwayWeb.{AccessPolicy, Configure, TimeText}
  alias IxwayWeb.Configure.{ChangeLog, Save, SettingRow}

  @behaviour IxwayWeb.Configure.Area

  # How many changes the panel lists, and how far back it reads to find them
  # among the ones the viewer may see.
  @changes 6
  @changes_read 30
  # Read at the moment of change, so it says what the refresh replaces.
  @load_prices_confirm "Refresh provider pricing? It loads catalogue rates and retires stale " <>
                         "catalogue rows. Overrides and negotiated rates stay."
  @meter_order %{"ready" => 0, "warn" => 1, "unset" => 2}

  @doc """
  Reads the page when Setup is the open area; clears it otherwise, so the
  other areas never pay for it.
  """
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(%{assigns: %{area: "setup"}} = socket),
    do:
      Phoenix.Component.assign(
        socket,
        :setup,
        setup_page(Ixway.Extensions.setup_flow(), socket.assigns)
      )

  def load(socket), do: Phoenix.Component.assign(socket, :setup, nil)

  defp setup_page(nil, assigns), do: read(assigns)

  defp setup_page(module, assigns), do: %{module: module, current_scope: assigns.current_scope}

  @doc "Reads the page again if it is showing: after a write, or a change from elsewhere."
  @spec refresh(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh(%{assigns: %{setup: %{}}} = socket), do: load(socket)
  def refresh(socket), do: socket

  defp read(assigns) do
    scope = assigns.current_scope
    open = AccessPolicy.configure_areas(scope)
    ids = Enum.filter(Readiness.ids(), &row_open?(Readiness.where(&1), open, scope))
    report = Readiness.report(ids)
    prices = prices(assigns)
    rows = Enum.map(report.rows, &present(&1, prices))

    counted = Enum.reject(rows, &(&1.id == :labeling and &1.state == :not_set))

    %{
      suggest_authenticator?:
        scope.user.identity_source == "local" and is_nil(scope.user.totp_secret),
      # The viewer's own control-MCP plans awaiting approval (ADR-0281).
      mcp_pending: Plans.pending_count(scope),
      # Whether to offer setup through a coding harness, and the viewer's own
      # tokens so the card can say it is already connected.
      mcp_tokens: if(Tokens.admin_read_eligible?(scope), do: Tokens.list(scope)),
      offer_intelligence?:
        !Ixway.ManagedPolicy.managed?() and !scope.user.intelligence_invitation_dismissed and
          Enum.any?(rows, &(&1.id == :labeling and &1.state == :not_set)),
      rows: rows,
      ready: Enum.count(counted, &(&1.state == :ready)),
      # The meter reads left to right from what is done to what is not.
      meter: counted |> Enum.map(& &1.tone) |> Enum.sort_by(&Map.fetch!(@meter_order, &1)),
      path: Enum.map(report.path, &step(&1, scope, open)),
      changes: changes(assigns, open)
    }
  end

  # Access opens to account managers too; its Credentials tab only to who
  # administers keys (`IxwayWeb.AccessPolicy.credential_admin?/1`), and its
  # Security tab to who sets sign-in policy.
  defp row_open?({"access", "credentials"}, open, scope),
    do: "access" in open and AccessPolicy.credential_admin?(scope)

  defp row_open?({"access", "security"}, open, scope),
    do: "access" in open and AccessPolicy.signin_manager?(scope)

  defp row_open?({area, tab}, open, _scope),
    do: area in open and (is_nil(tab) or Enum.any?(Configure.pages(area), &(&1.id == tab)))

  defp present(row, prices) do
    {glyph, word, tone} = state(row.state)
    word = if row.id == :labeling and row.state == :not_set, do: "Optional", else: word
    path = Configure.tab_path(row.area, row.tab)

    action =
      case row.action do
        :load_prices ->
          if prices, do: %{kind: :load_prices, prices: prices}

        {:open_profile, name} ->
          %{
            kind: :open_profile,
            name: name,
            path: Configure.tab_path("routing", "profiles", profile: name)
          }

        nil ->
          nil
      end

    Map.merge(row, %{
      glyph: glyph,
      word: word,
      tone: tone,
      path: path,
      where: where_label(row.area, row.tab),
      docs: Ixway.Docs.url(row.doc),
      action: action
    })
  end

  defp state(:ready), do: {"✓", "Ready", "ready"}
  defp state(:attention), do: {"↷", "Needs attention", "warn"}
  defp state(:not_set), do: {"◌", "Not set", "unset"}

  defp where_label(slug, tab) do
    area = Configure.area(slug)

    case tab && Enum.find(Configure.pages(slug), &(&1.id == tab)) do
      %{label: label} -> "#{area.label} › #{label}"
      _first -> area.label
    end
  end

  # The path says whether a step is done, never what was configured, so it
  # shows to every reader of Setup. Link only to destinations they may discover.
  defp step(step, scope, open),
    do: decorate_step(Map.put(step, :link, step_path(step.id, scope, open)))

  defp decorate_step(%{state: state} = step) do
    {icon, word} =
      case state do
        :done -> {"hero-check", "Done"}
        :next -> {"hero-arrow-right", "Next"}
        :todo -> {"hero-ellipsis-horizontal", "To do"}
      end

    Map.merge(step, %{icon: icon, word: word})
  end

  @doc "First-run progress and, when visible, full readiness for Settings and notifications."
  @spec progress(scope :: Ixway.Accounts.Scope.t(), full? :: boolean()) :: map() | nil
  def progress(scope, full?) do
    open = AccessPolicy.configure_areas(scope)

    if "setup" in open, do: progress(Ixway.Extensions.setup_flow(), scope, open, full?)
  end

  defp progress(module, scope, _open, _full?) when is_atom(module) and not is_nil(module) do
    Map.update!(module.progress(scope), :steps, &Enum.map(&1, fn step -> decorate_step(step) end))
  end

  defp progress(nil, scope, open, full?) do
    steps = Enum.map(Readiness.notification_path(), &step(&1, scope, open))

    complete? = full? and Enum.all?(steps, &(&1.state == :done)) and Readiness.complete?()

    %{
      title: "Your first request",
      next: next_action(complete?),
      steps: steps,
      complete?: complete?
    }
  end

  defp next_action(true),
    do: %{
      title: "Setup complete",
      detail: "The gateway setup checks are complete.",
      path: "/configure/setup",
      action: "Review setup"
    }

  defp next_action(false),
    do: %{
      title: "Gateway connected",
      detail:
        "Your first request arrived. Choose optional features in Settings when you're ready.",
      path: "/configure/setup",
      action: "Continue setup"
    }

  defp step_path(:provider, _scope, open),
    do: if("providers" in open, do: Configure.tab_path("providers", "cloud", new: "provider"))

  defp step_path(:client, scope, _open) do
    if AccessPolicy.discoverable?(IxwayWeb.HarnessLive, scope),
      do: ~p"/me/keys/connect"
  end

  defp step_path(:first_request, scope, _open) do
    if AccessPolicy.allowed?(IxwayWeb.RequestLive.Index, scope), do: ~p"/requests?mode=live"
  end

  # Load prices runs the operation Instance › Operations runs, so it is
  # offered on that operation's terms: the host may hold it, and it needs the
  # maintenance permission with a current sign-in.
  defp prices(assigns) do
    scope = assigns.current_scope

    case Enum.find(assigns.operation_definitions, &(&1.kind == "pricing_seed")) do
      nil -> nil
      definition -> price_action(scope, definition, assigns.operations)
    end
  end

  defp price_action(scope, definition, operations) do
    blocked =
      cond do
        definition.managed_locked -> "Managed by your host"
        Access.allowed?(scope, :maintenance_run) -> nil
        holds?(scope, :maintenance_run) -> "Sign in again to load prices"
        true -> "Loading prices needs an owner or operator"
      end

    %{
      blocked: blocked,
      busy?:
        Enum.any?(
          operations,
          &(&1.kind == "pricing_seed" and &1.status in ~w(queued running))
        )
    }
  end

  defp holds?(scope, action) do
    case Access.current(scope) do
      %{permissions: %MapSet{} = permissions} -> MapSet.member?(permissions, action)
      _no_account -> false
    end
  end

  # The newest changes to settings whose area the viewer may open. Restore
  # undoes a change: it puts back the value the change replaced. It is offered
  # on a key's newest change only, while that change is still in force, and
  # only for a generic setting row, the rows History restores.
  defp changes(assigns, open) do
    definitions = Map.new(Settings.definitions(), &{&1.key, &1})
    rows = Map.new(assigns.operator_settings, &{&1.key, &1})

    shown =
      @changes_read
      |> ChangeLog.latest()
      |> Enum.filter(&change_open?(&1, definitions, open, assigns.current_scope))
      |> Enum.take(@changes)
      |> ChangeLog.describe()

    blocks =
      shown
      |> Enum.flat_map(&List.wrap(change_setting(rows, &1)))
      |> SettingRow.edit_blocks(assigns.current_scope, nil)

    shown
    |> Enum.map_reduce(MapSet.new(), fn
      %{kind: :configuration} = change, seen ->
        {%{
           id: change.id,
           key: nil,
           what: change.what,
           values: change.values,
           who: ChangeLog.who(change),
           at: TimeText.display(change.inserted_at, :short),
           plan_id: change.plan_id,
           restore: nil
         }, seen}

      change, seen ->
        definition = definitions[change.key]
        setting = rows[change.key]

        restore =
          if setting && not MapSet.member?(seen, change.key) && in_force?(setting, change),
            do: %{
              revision: assigns.setting_revisions[change.key],
              blocked: blocks[change.key],
              confirm: restore_confirm(setting, change)
            }

        {%{
           id: change.id,
           key: change.key,
           what: "#{Configure.area(definition.area).label} · #{definition.label}",
           values: values(definition, change),
           who: ChangeLog.who(change),
           at: TimeText.display(change.inserted_at, :short),
           plan_id: change.plan_id,
           restore: restore
         }, MapSet.put(seen, change.key)}
    end)
    |> elem(0)
  end

  # A setting change shows where its area opens. A project or key change
  # shows to an organization admin; a price change where Pricing opens.
  defp change_open?(%{kind: :setting, key: key}, definitions, open, _scope),
    do:
      Ixway.ManagedPolicy.visible?(key) and definitions[key] != nil and
        definitions[key].area in open

  defp change_open?(%{subject_type: type}, _definitions, open, _scope)
       when type in ["price", "price_seed"],
       do: "pricing" in open

  defp change_open?(_change, _definitions, open, scope),
    do: "access" in open and holds?(scope, :operator_manage)

  defp change_setting(rows, %{kind: :setting, key: key}), do: rows[key]
  defp change_setting(_rows, _change), do: nil

  defp in_force?(%{source: :store, value: value}, %{new_value: %{"value" => stored}}),
    do: same?(value, stored)

  defp in_force?(%{source: source}, %{new_value: nil}), do: source != :store
  defp in_force?(_setting, _change), do: false

  defp same?(:infinity, "infinity"), do: true
  defp same?(value, stored), do: value == stored

  defp values(definition, change) do
    case {SettingRow.value_text(definition, change.old_value),
          SettingRow.value_text(definition, change.new_value)} do
      {"document", _new} -> if(change.new_value, do: "saved", else: "reset")
      {old, new} -> "#{old} → #{new}"
    end
  end

  defp restore_confirm(%{key: "gateway.topology"}, _change),
    do:
      "Restore the topology saved before this change? It replaces every backend, model " <>
        "declaration, routing profile and savings baseline saved now; the current version " <>
        "stays in History."

  defp restore_confirm(setting, change),
    do: "Restore #{setting.label} to #{SettingRow.value_text(setting, change.old_value)}?"

  @impl true
  def tab(%{setup: %{module: _}} = assigns) do
    ~H"""
    <.live_component
      module={@setup.module}
      id="deployment-setup"
      current_scope={@setup.current_scope}
    />
    """
  end

  def tab(assigns) do
    ~H"""
    <div id="setup" class="space-y-5">
      <.progress :if={@setup.meter != []} meter={@setup.meter} ready={@setup.ready} />
      <.link
        :if={@setup.mcp_pending > 0}
        id="setup-mcp-pending"
        navigate="/configure/mcp-changes"
        class="flex items-center gap-2 rounded-box border border-info/30 bg-info/5 px-4 py-2 text-sm"
      >
        <.icon name="hero-clipboard-document-check" class="size-4" />
        <span>
          {@setup.mcp_pending} MCP {if @setup.mcp_pending == 1, do: "change", else: "changes"} waiting for approval
        </span>
        <span class="ml-auto link">Review →</span>
      </.link>
      <IxwayWeb.OnboardingComponents.mcp_callout
        :if={@setup.mcp_tokens}
        id="setup-mcp"
        tokens={@setup.mcp_tokens}
      />
      <div class="grid items-start gap-3 xl:grid-cols-[minmax(0,2fr)_minmax(0,1fr)]">
        <.readiness rows={@setup.rows} />

        <div class="min-w-0 space-y-3">
          <.panel id="setup-path" title="Setup Path">
            <.first_request_path steps={@setup.path} />
            <div
              :if={Enum.all?(@setup.path, &(&1.state == :done))}
              id="setup-next"
              class="border-t border-base-300 p-4"
            >
              <div :if={@setup.offer_intelligence?} id="setup-intelligence-invitation">
                <h3 class="font-semibold">Put Ixway Intelligence to work</h3>
                <p class="mt-1 text-sm text-muted">
                  Label activity, ask about usage, or evaluate routing decisions.
                  Choose the features and where their models run.
                </p>
                <div class="mt-3 flex flex-wrap gap-2">
                  <.link navigate={~p"/configure/intelligence"} class="btn btn-sm btn-primary">
                    Set up Ixway Intelligence
                  </.link>
                  <button
                    type="button"
                    id="setup-intelligence-later"
                    class="btn btn-sm btn-ghost"
                    phx-click="defer_intelligence"
                  >
                    Maybe later
                  </button>
                </div>
              </div>
              <h3 :if={!@setup.offer_intelligence?} class="font-semibold">
                Your gateway is serving requests
              </h3>
              <ul class="mt-2 space-y-1 text-sm">
                <li
                  :for={row <- @setup.rows}
                  :if={row.state != :ready && row.path && row.id != :labeling}
                >
                  <.link navigate={row.path} class="link">{row.title}</.link>
                </li>
              </ul>
            </div>
          </.panel>

          <div
            :if={@setup.suggest_authenticator?}
            class="rounded-box border border-base-300 p-4 text-sm"
          >
            <h3 class="font-semibold">Protect your account</h3>
            <p class="my-1">We recommend an authenticator for owners and operators.</p>
            <.link navigate="/users/security" class="link">Set up an authenticator</.link>
          </div>

          <.panel id="setup-changes" title="Recent Configuration Changes">
            <.recent_changes changes={@setup.changes} />
          </.panel>
        </div>
      </div>
    </div>
    """
  end

  attr :meter, :list, required: true
  attr :ready, :integer, required: true

  defp progress(assigns) do
    ~H"""
    <section id="setup-progress" class="ix-setup-progress" aria-labelledby="setup-progress-title">
      <div class="ix-setup-progress-text">
        <h2 id="setup-progress-title">Setup progress</h2>
        <p><b>{@ready} of {length(@meter)}</b> ready</p>
      </div>
      <div
        class="ix-setup-progress-track"
        role="meter"
        aria-label="Setup readiness"
        aria-valuemin="0"
        aria-valuenow={@ready}
        aria-valuemax={length(@meter)}
      >
        <i :for={tone <- @meter} class={"is-#{tone}"}></i>
      </div>
    </section>
    """
  end

  attr :rows, :list, required: true
  attr :prefix, :string, default: "setup", doc: "the DOM id prefix"

  @doc """
  The readiness list: one row per thing the gateway needs, each a state word,
  what is true now, its action and the place that changes it.
  """
  @spec readiness(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def readiness(assigns) do
    ~H"""
    <section id={"#{@prefix}-readiness"} aria-label="Readiness" class="ix-setup min-w-0">
      <div class="ix-setup-head" aria-hidden="true">
        <span>State</span><span>What is true now</span>
      </div>
      <p :if={@rows == []} id={"#{@prefix}-no-rows"} class="px-4 py-3 text-sm text-muted">
        Nothing on this list is yours to configure.
      </p>
      <div
        :for={row <- @rows}
        id={"#{@prefix}-row-#{row.id}"}
        data-state={row.state}
        class={["ix-setup-row", "is-#{row.tone}"]}
      >
        <span class="ix-setup-state">
          <span aria-hidden="true">{row.glyph}</span> {row.word}
        </span>
        <div class="ix-setup-body">
          <p class="ix-setup-title">{row.title}</p>
          <p class="ix-setup-detail">
            {row.detail}
            <.link
              href={row.docs}
              target="_blank"
              id={"#{@prefix}-docs-#{row.id}"}
              class="link ix-setup-docs"
            >
              How this works
            </.link>
          </p>
        </div>
        <div class="ix-setup-actions">
          <.row_action :if={row.action} prefix={@prefix} id={row.id} action={row.action} />
          <%!-- Access is its own LiveView, so a row there navigates. --%>
          <.link
            patch={if(row[:area] != "access", do: row.path)}
            navigate={if(row[:area] == "access", do: row.path)}
            id={"#{@prefix}-where-#{row.id}"}
            class="ix-setup-where btn btn-ghost btn-square btn-sm"
            aria-label={"Open #{row.where} for #{row.title}"}
            title={row.where}
          >
            <.icon name="hero-arrow-right" class="size-5" />
          </.link>
        </div>
      </div>
    </section>
    """
  end

  attr :steps, :list, required: true
  attr :prefix, :string, default: "setup", doc: "the DOM id prefix"

  @doc "The steps from a new installation to a first successful request, each done, next or to do."
  @spec first_request_path(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def first_request_path(assigns) do
    ~H"""
    <ol class="ix-setup-path">
      <li
        :for={step <- @steps}
        id={"#{@prefix}-step-#{step.id}"}
        data-state={step.state}
        class={"is-#{step.state}"}
      >
        <span class="ix-setup-glyph" aria-hidden="true"><.icon name={step.icon} class="size-4" /></span>
        <span class="sr-only">{step.word}:</span>
        <span>
          <.link :if={step.link} navigate={step.link} class="link">{step.label}</.link>
          <span :if={!step.link}>{step.label}</span>
          <span :if={step.note} class="text-muted">{" — " <> step.note}</span>
        </span>
      </li>
    </ol>
    """
  end

  attr :changes, :list, required: true

  defp recent_changes(assigns) do
    ~H"""
    <p :if={@changes == []} id="setup-changes-empty" class="px-4 py-3 text-sm text-muted">
      No changes recorded yet.
    </p>
    <ul :if={@changes != []} class="ix-setup-changes">
      <li :for={change <- @changes} id={"setup-change-#{change.id}"}>
        <div class="min-w-0">
          <p class="ix-setup-change">{change.what} · {change.values}</p>
          <p class="text-xs text-muted">
            {change.who} · {change.at}
            <span :if={change.plan_id}>
              · <ChangeLog.via_plan id={"setup-change-plan-#{change.id}"} plan_id={change.plan_id} />
            </span>
          </p>
        </div>
        <SettingRow.restore_button
          :if={change.restore}
          id={"setup-restore-#{change.id}"}
          key={change.key}
          change={change.id}
          revision={change.restore.revision}
          to="before"
          confirm={change.restore.confirm}
          disabled={change.restore.blocked != nil}
          title={change.restore.blocked}
        />
      </li>
    </ul>
    """
  end

  attr :prefix, :string, required: true
  attr :id, :atom, required: true
  attr :action, :map, required: true

  defp row_action(%{action: %{kind: :load_prices}} = assigns) do
    assigns = assign(assigns, :confirm, @load_prices_confirm)

    ~H"""
    <span class="ix-setup-action">
      <button
        id={"#{@prefix}-load-prices"}
        type="button"
        phx-click="setup_load_prices"
        disabled={@action.prices.blocked != nil or @action.prices.busy?}
        data-confirm={@confirm}
        class="btn btn-outline btn-sm"
      >
        {if @action.prices.busy?, do: "Loading prices…", else: "Load prices"}
      </button>
      <span
        :if={@action.prices.blocked}
        id={"#{@prefix}-load-prices-blocked"}
        class="ix-setting-blocked"
      >
        <.icon name="hero-lock-closed" class="size-3.5" />{@action.prices.blocked}
      </span>
    </span>
    """
  end

  defp row_action(%{action: %{kind: :open_profile}} = assigns) do
    ~H"""
    <.link patch={@action.path} id={"#{@prefix}-action-#{@id}"} class="btn btn-outline btn-sm">
      Open profile
    </.link>
    """
  end

  @impl true
  def events, do: ~w(setup_load_prices defer_intelligence)

  @impl true
  def handle_event(
        "defer_intelligence",
        _params,
        %{assigns: %{setup: %{offer_intelligence?: true}}} = socket
      ) do
    scope = socket.assigns.current_scope

    case Accounts.dismiss_intelligence_invitation(scope.user) do
      {:ok, user} ->
        {:noreply, socket |> assign(:current_scope, %{scope | user: user}) |> refresh()}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not save your setup preference.")}
    end
  end

  def handle_event("defer_intelligence", _params, socket), do: {:noreply, socket}

  def handle_event("setup_load_prices", _params, socket) do
    scope = socket.assigns.current_scope

    case Operations.request(scope, "pricing_seed", %{"confirmation" => "pricing_seed"}, "setup") do
      {:ok, _operation} ->
        {:noreply,
         socket
         |> put_flash(:info, "Loading prices. Pricing updates here when the refresh finishes.")
         |> Phoenix.Component.assign(:operations, Operations.list())
         |> refresh()}

      {:error, %Ecto.Changeset{errors: [lock_key: _errors]}} ->
        {:noreply, put_flash(socket, :error, "A pricing refresh is already running.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Prices were not loaded: #{Save.describe_failure(reason)}.")}
    end
  end
end
