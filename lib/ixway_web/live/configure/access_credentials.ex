defmodule IxwayWeb.Configure.AccessCredentials do
  @moduledoc """
  Access › Credentials and Access › Secrets: key issuance, the key inventory
  and the encrypted credential vault, rendered and answered inside
  `IxwayWeb.AccessLive` (they moved there from Instance › Sign-in &
  credentials).

  ## Who sees them

  Credentials opens to a reader whose role holds `credential_issue` and who
  administers keys in at least one project (`credentials?/1`): owners,
  operators and project administrators. The inventory is
  `Ixway.Gateway.Keys.list_keys/1`, so each reader sees the keys of the
  projects they administer and their own. Members issue their own keys on
  Personal › Keys & connections. Secrets opens to `secret_manage` (`secrets?/1`), which is
  how a security administrator reaches the vault. Every write is checked
  again by the context it calls — `Keys` on `credential_issue`, `Secrets` on
  `secret_manage` — so a forged event is refused there.

  ## Minting a key

  This is the one screen that issues a credential, so two rules hold. The
  token is shown **once** and never stored — only its SHA-256 goes to the
  database, and there is no recovery path, which is the point. And revocation
  is a status change rather than a delete: the ledger references the key, and
  spend history that vanished when a key was retired would be worse than
  useless. The key list stays live through `Ixway.Gateway.Keys`'s topic, and
  that refresh never touches `:minted`.

  ## One save convention?

  These editors stay forms with their own submit, not rows of the staged
  review (ADR-0248 decision 2). A mint returns a token that exists only in
  the response, and a vault write carries a plaintext credential; staging
  either in a draft would hold the secret in page state until review, which
  is the posture the vault exists to avoid. Key routing access is a
  per-key, version-fenced edit, not a setting.

  ## The effective view

  Each key row opens "Effective Settings": the default profile the
  gateway applies and the level that supplied it (the projected answer in
  `Ixway.Gateway.RoutingPolicy`, the ETS row the request path reads), its
  rate limits against the project ceiling that clamps them, and whether its
  bodies are stored.
  """

  use IxwayWeb, :html

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]
  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2]

  import IxwayWeb.Configure.AccessCredentials.KeyDialogs

  alias Ixway.{Access, Admin, Harness, Org}
  alias Ixway.Execution
  alias Ixway.Gateway.{Key, Keys, NewKeyCapture, Registry, RoutingPolicy}
  alias Ixway.LocalInference.Control
  alias Ixway.Observe.{Extract, Spend}
  alias Ixway.Operator.{KeyInventory, Secrets, SecretsCache, Settings}
  alias Ixway.Query.Filter
  alias IxwayWeb.{AccessPolicy, Charts, Configure}
  alias IxwayWeb.Configure.Save
  alias IxwayWeb.{Drill, TimeText}

  @minted_dialects ~w(anthropic openai_chat responses)
  @events ~w(mint minted_view update_key dismiss_minted revoke filter_keys save_secret delete_secret)

  @doc "The events these tabs answer."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "Whether `scope` may open Access › Credentials (`IxwayWeb.AccessPolicy.credential_admin?/1`)."
  @spec credentials?(scope :: term()) :: boolean()
  def credentials?(scope), do: IxwayWeb.AccessPolicy.credential_admin?(scope)

  @doc "Whether `scope` may open Access › Secrets (`IxwayWeb.AccessPolicy.secret_manager?/1`)."
  @spec secrets?(scope :: term()) :: boolean()
  def secrets?(scope), do: IxwayWeb.AccessPolicy.secret_manager?(scope)

  @doc "The assigns both tabs read, set once on mount."
  @spec init(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    if Phoenix.LiveView.connected?(socket) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Keys.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, SecretsCache.topic())
    end

    socket
    |> assign(:minted, nil)
    |> assign(:key_form, new_key_form())
    |> assign(:secret_form, to_form(%{}, as: :secret))
    |> assign(:key_status, ["active"])
    |> assign(:focus_key, nil)
    |> assign(:editing_key_id, nil)
    |> assign(:mint_open, false)
    |> assign(:secret_editing, nil)
    |> load()
  end

  @doc "Reads what the tabs render; after a write, so the page shows what was saved."
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket) do
    scope = socket.assigns.current_scope

    socket
    |> assign(:can_issue_keys, Access.allowed?(scope, :credential_issue))
    |> assign(:can_switch_policy, Access.allowed?(scope, :configure_gateway))
    |> assign(:can_manage_secrets, Access.allowed?(scope, :secret_manage))
    |> assign(:mint_project, Execution.project_scope(nil))
    |> assign(:routing_profiles, Registry.intents())
    |> assign(:instance_capture?, Settings.value!("gateway.raw_capture"))
    |> assign(:capture_lock, capture_lock())
    |> assign(:ephemeral_tier?, Extract.ephemeral_tier?())
    |> assign(:secrets, if(secrets?(scope), do: Secrets.list(), else: []))
    |> load_keys()
  end

  @doc "The key list and what its rows show beside each key."
  @spec load_keys(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load_keys(socket) do
    scope = socket.assigns.current_scope
    keys = if credentials?(scope), do: Admin.list_keys(scope), else: []
    ids = MapSet.new(keys, & &1.id)

    mapping = Org.mapping()

    socket
    |> assign(:keys, keys)
    |> assign(:key_history_ids, MapSet.intersection(KeyInventory.history_ids(), ids))
    |> assign(:key_budgets, key_budgets(ids))
    |> assign(:key_principals, Map.take(key_principals(mapping), MapSet.to_list(ids)))
    |> assign(:key_units, mapping.units)
  end

  @doc """
  Applies the address when the Credentials tab opens: its key filter, and
  the focused key row, and which dialog is open — `edit=<key id>` for a key's editor,
  `new=key` for Add key. The editor opens only on a key the reader's list
  holds, so an address cannot open a key outside their scope.
  """
  @spec open(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open(socket, params) do
    status = filter_status(Map.get(params, "keys", "active"))

    socket
    |> assign(:key_status, status)
    |> assign(:focus_key, focused_key(params["focus"]))
    |> assign(:editing_key_id, params["edit"])
    |> mint_intent(params)
    |> load_keys()
  end

  defp focused_key("key-" <> id), do: id
  defp focused_key(_param), do: nil

  @doc """
  Applies the address when the Secrets tab opens: `secret=new` opens Add
  credential, `secret=<name>` opens Replace for a stored one.
  """
  @spec open_secrets(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open_secrets(socket, params) do
    editing =
      case params["secret"] do
        "new" -> :new
        name -> Enum.find(socket.assigns.secrets, &(&1.name == name))
      end

    socket
    |> assign(:secret_editing, editing)
    |> assign(:secret_form, to_form(%{}, as: :secret))
  end

  # A Model specs link asks for a local workflow key; it opens Add key with
  # that authority chosen. Closing the dialog drops the draft.
  defp mint_intent(socket, %{"credential" => "qualified"}) do
    if Control.owner(socket.assigns.current_scope) == :ok,
      do:
        assign(socket,
          key_form:
            to_form(
              %{"status" => "qualified", "raw_capture" => to_string(NewKeyCapture.default())},
              as: :key
            ),
          mint_open: true
        ),
      else: mint_intent(socket, %{})
  end

  defp mint_intent(socket, %{"new" => "key"}) do
    if socket.assigns.mint_open,
      do: socket,
      else: assign(socket, key_form: new_key_form(), mint_open: true)
  end

  defp mint_intent(socket, _params),
    do: assign(socket, key_form: new_key_form(), mint_open: false)

  attr :current_scope, :any, required: true
  attr :flash, :map, default: %{}
  attr :minted, :any, required: true
  attr :keys, :list, required: true
  attr :key_status, :list, required: true
  attr :key_form, :any, required: true
  attr :key_history_ids, :any, required: true
  attr :key_budgets, :map, required: true
  attr :key_principals, :map, required: true
  attr :key_units, :map, required: true
  attr :focus_key, :string, required: true
  attr :editing_key_id, :string, default: nil
  attr :mint_open, :boolean, default: false
  attr :routing_profiles, :list, required: true
  attr :mint_project, :any, required: true
  attr :ephemeral_tier?, :boolean, required: true
  attr :instance_capture?, :boolean, required: true
  attr :can_issue_keys, :boolean, required: true
  attr :can_switch_policy, :boolean, default: false
  attr :capture_lock, :atom, default: nil

  @doc "Access › Credentials."
  @spec credentials(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def credentials(assigns) do
    visible_keys =
      Enum.filter(assigns.keys, &(assigns.key_status == [] or &1.status in assigns.key_status))

    assigns =
      assign(assigns,
        visible_keys: visible_keys,
        editing: Enum.find(assigns.keys, &(&1.id == assigns.editing_key_id)),
        close_path: keys_path(assigns.key_status)
      )

    ~H"""
    <div
      id="access-credentials-tab"
      class="space-y-6"
      phx-hook="SettingsNavigation"
      data-settings-locations="{}"
    >
      <section
        :if={@minted}
        id="minted-token"
        aria-labelledby="minted-token-title"
        class="space-y-3 rounded-box border border-success/40 bg-success/5 p-4"
      >
        <div class="flex items-start justify-between gap-4">
          <div class="flex items-start gap-3">
            <.icon name="hero-key" class="mt-0.5 size-5 shrink-0 text-success" />
            <div>
              <p id="minted-token-title" class="font-semibold">
                Key “{@minted.name}” created
              </p>
              <p class="text-sm text-base-content/70">
                Shown once. Copy it now; only its hash is stored.
              </p>
              <p id="minted-token-budget" class="text-sm text-base-content/70">
                {budget_summary(@minted.budget_usd, @minted.budget_window)}
              </p>
            </div>
          </div>
          <button id="dismiss-minted-token" phx-click="dismiss_minted" class="btn btn-sm">
            Done
          </button>
        </div>

        <.copy_block id="minted-token-secret" value={@minted.token} label="key" wrap />

        <p :if={@minted.status == "qualified"} id="minted-local-scope" class="text-sm">
          Local workflow only. Current grant required; buffered OpenAI Chat only. <.link
            navigate={Configure.path("providers")}
            class="link"
          >Continue in Model specs</.link>.
          <.link
            href={Ixway.Docs.url("providers-and-models#local-trials")}
            target="_blank"
            class="link"
          >Local trials guide</.link>
        </p>
        <div :if={@minted.status == "active"} id="client-configuration" class="space-y-2">
          <p class="text-sm">
            Base URL <code>{IxwayWeb.Endpoint.url()}</code>. The key goes in the
            <code>x-ixway-key</code>
            header (or as a Bearer token), read from <code>{Harness.key_env()}</code>.
            <span :if={@minted.profile}>
              The client sends the routing profile <code>{@minted.profile}</code>
              as its model; Ixway picks the backend.
            </span>
          </p>
          <div class="flex flex-wrap items-center gap-2">
            <div role="group" aria-label="Harness" class="join">
              <button
                :for={dialect <- ~w(anthropic openai_chat responses)}
                type="button"
                id={"minted-dialect-#{dialect}"}
                phx-click="minted_view"
                phx-value-dialect={dialect}
                phx-value-login={@minted.login}
                aria-pressed={to_string(@minted.dialect == dialect)}
                class={["btn btn-xs join-item", @minted.dialect == dialect && "btn-active"]}
              >
                {minted_dialect_label(dialect)}
              </button>
            </div>
            <button
              type="button"
              id="minted-login-toggle"
              phx-click="minted_view"
              phx-value-dialect={@minted.dialect}
              phx-value-login={if(@minted.login == :client, do: "gateway", else: "client")}
              aria-pressed={to_string(@minted.login == :client)}
              class={["btn btn-xs", @minted.login == :client && "btn-active"]}
            >
              Harness signs in with its own login
            </button>
          </div>
          <.copy_block
            id="minted-configuration"
            value={minted_configuration(@minted)[@minted.dialect]}
            label={"#{minted_dialect_label(@minted.dialect)} configuration"}
          />
        </div>
      </section>

      <.panel
        title="Inference Keys"
        subtitle="Gateway access and limits"
      >
        <:info label="About inference keys">
          Access to the gateway, budgets, rate limits and capture.
          <.link href={Ixway.Docs.url("access#keys")} target="_blank" class="link">How keys work</.link>
        </:info>
        <:actions>
          <Controls.add_button
            id="key-add"
            label="Add key"
            click={JS.patch(keys_path(@key_status, new: "key"))}
            disabled={!@can_issue_keys}
          />
        </:actions>
        <div class="flex flex-wrap items-center justify-between gap-3 border-b border-base-300 px-4 py-3">
          <p class="text-sm text-base-content/70">
            Inference keys for people or apps; scoped platform keys.
          </p>
          <.link navigate={~p"/me/keys"} class="btn btn-outline btn-sm">Manage API keys</.link>
        </div>
        <p
          :if={
            AccessPolicy.configure_area?("providers", @current_scope) or
              AccessPolicy.discoverable?(IxwayWeb.HarnessLive, @current_scope)
          }
          id="key-model-access-help"
          class="px-4 pt-3 text-xs text-base-content/65"
        >
          <span :if={AccessPolicy.configure_area?("providers", @current_scope)}>Add models in
          <.link
            id="key-model-access-providers"
            navigate={Configure.area_path("providers")}
            class="link"
          >Providers &amp; Models</.link></span><span :if={
            AccessPolicy.discoverable?(IxwayWeb.HarnessLive, @current_scope)
          }>; harness keys on <.link
            id="key-model-access-connect"
            navigate="/me/keys/connect"
            class="link"
          >Connect a harness</.link></span>.
          <.info label="About key model access">
            A key can be limited to chosen routing profiles, or reach every configured model it
            can sign in to. A Codex subscription account names its own allowed keys and models,
            below.
          </.info>
        </p>
        <.form
          for={to_form(%{"status" => @key_status}, as: :key_filter)}
          id="key-status-filter"
          phx-change="filter_keys"
          class="px-4 pt-3"
        >
          <input type="hidden" name="key_filter[status][]" value="" />
          <.input
            id="key-status"
            name="key_filter[status][]"
            multiple
            value={@key_status}
            type="select"
            label="Show keys"
            options={[
              {"Active", "active"},
              {"Local workflow only", "qualified"},
              {"Archived (revoked)", "revoked"},
              {"All statuses", ""}
            ]}
          />
        </.form>
        <p
          :if={@key_status == [] or "revoked" in @key_status}
          class="px-4 pb-3 text-xs text-base-content/60"
        >
          Revoked keys are archived and cannot authenticate. Their identities stay available for
          historical and late-arriving logs.
        </p>
        <%!--
          A row's click opens its editor. The key's requests and its
          principal on Workforce (ADR-0065) are named items in its ⋯ menu,
          never the row click.
        --%>
        <div id="settings-keys">
          <p :if={@visible_keys == []} id="settings-keys-empty" class="px-4 py-6 text-base-content/60">
            {if @key_status == [], do: "No keys.", else: "No #{Enum.join(@key_status, " or ")} keys."}
          </p>
          <.live_component
            :if={@visible_keys != []}
            module={IxwayWeb.DataTable}
            id="settings-keys-table"
            rows={@visible_keys}
            row_id={& &1.id}
            focus_id={@focus_key}
            row_drill={&keys_path(@key_status, edit: &1.id)}
            row_patch
            row_height={64}
          >
            <:col :let={key} label="Name" sort={:name} class="font-medium">
              <span id={"key-#{key.id}"} class="block truncate">{key.name}</span>
              <span
                :if={key.status == "qualified"}
                class="block truncate text-xs font-normal text-muted"
              >
                Local workflow only · requires a current task grant
              </span>
              <span
                :if={key.status == "revoked"}
                class="block text-xs font-normal text-base-content/60"
                id={"key-#{key.id}-history"}
              >
                {if MapSet.member?(@key_history_ids, key.id),
                  do: "History retained",
                  else: "No recorded activity yet"}
              </span>
            </:col>
            <:col :let={key} label="Status" field={:status} sort={&key_status_label/1}>
              <span class="badge badge-sm badge-ghost">{key_status_label(key)}</span>
            </:col>
            <:col :let={key} label="Routing profile" width={220}>
              <span id={"key-#{key.id}-profile"} class="block text-xs">
                <%= case profile_column(key, @key_units) do %>
                  <% :requested -> %>
                    <span class="text-base-content/70">Requested model</span>
                  <% {intent, nil} -> %>
                    <code>{intent}</code>
                  <% {intent, source} -> %>
                    <code>{intent}</code> <span class="text-base-content/60">· {source}</span>
                <% end %>
                <span
                  :if={is_list(key.allowed_intents)}
                  id={"key-#{key.id}-profile-limit"}
                  class="block text-base-content/60"
                >
                  limited to {profile_count(key.allowed_intents)}
                </span>
              </span>
            </:col>
            <:col :let={key} label="Budget" sort={:budget_usd} align="right" class="is-num">
              <.money amount={key.budget_usd} />
              <span :if={key.budget_window} class="block text-xs text-base-content/60">
                {window_label(key.budget_window)}
              </span>
            </:col>
            <:col
              :let={key}
              label="Spent"
              field={:spent}
              sort={&(@key_budgets[&1.id] && @key_budgets[&1.id].spent_usd)}
              align="right"
              class="is-num text-xs"
              width={200}
            >
              <%= case @key_budgets[key.id] do %>
                <% nil -> %>
                  <span class="text-base-content/50">—</span>
                <% budget -> %>
                  <Charts.meter
                    id={"key-#{key.id}-burndown"}
                    label="Budget"
                    value={budget.spent_usd}
                    limit={budget.budget_usd}
                    unit={:usd}
                    size={:compact}
                    drill={~p"/spend" <> "#spend-burndown"}
                  />
              <% end %>
            </:col>
            <:col :let={key} label="RPM / TPM" sort={:rpm_limit} align="right" class="is-num text-xs">
              {key.rpm_limit || "∞"} / {key.tpm_limit || "∞"}
            </:col>
            <:col :let={key} label="Capture" field={:capture} sort={&capture_label/1}>
              <span :if={Key.private?(key)} class="badge badge-xs badge-warning">
                private
              </span>
              <span :if={not Key.private?(key)} class="badge badge-xs badge-ghost">
                {capture_label(key)}
              </span>
            </:col>
            <:col :let={key} label="Actions" align="right" width={72}>
              <Controls.row_menu id={"key-#{key.id}-menu"} label={"Actions for key #{key.name}"}>
                <:item
                  id={"key-#{key.id}-menu-edit"}
                  label="Edit"
                  icon="hero-pencil-square"
                  click={JS.patch(keys_path(@key_status, edit: key.id))}
                />
                <:item
                  id={"key-#{key.id}-menu-requests"}
                  label="View requests"
                  icon="hero-magnifying-glass"
                  navigate={key_requests_href(key)}
                />
                <:item
                  :if={@key_principals[key.id]}
                  id={"key-#{key.id}-menu-workforce"}
                  label="Open on Workforce"
                  icon="hero-user"
                  navigate={Drill.to({:principal, @key_principals[key.id]}, %{via: :settings})}
                />
                <:item
                  :if={key.status in ["active", "qualified"]}
                  id={"key-#{key.id}-menu-revoke"}
                  label="Revoke key"
                  icon="hero-no-symbol"
                  click="revoke"
                  values={%{id: key.id, revision: key.credential_version}}
                  disabled={!@can_issue_keys}
                  danger
                  confirm={revoke_confirmation(key)}
                />
              </Controls.row_menu>
            </:col>
          </.live_component>
        </div>
      </.panel>

      <.key_editor
        :if={@editing}
        key={@editing}
        close_path={@close_path}
        flash={@flash}
        routing_profiles={@routing_profiles}
        instance_capture?={@instance_capture?}
        can_issue_keys={@can_issue_keys}
        can_switch_policy={@can_switch_policy}
      />

      <.mint_dialog
        :if={@mint_open}
        close_path={@close_path}
        flash={@flash}
        current_scope={@current_scope}
        key_form={@key_form}
        routing_profiles={@routing_profiles}
        mint_project={@mint_project}
        ephemeral_tier?={@ephemeral_tier?}
        instance_capture?={@instance_capture?}
        can_issue_keys={@can_issue_keys}
        capture_lock={@capture_lock}
      />
    </div>
    """
  end

  attr :secrets, :list, required: true
  attr :secret_form, :any, required: true
  attr :secret_editing, :any, default: nil
  attr :flash, :map, default: %{}
  attr :can_manage_secrets, :boolean, required: true

  @doc "Access › Secrets."
  @spec secrets(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def secrets(assigns) do
    ~H"""
    <div
      id="access-secrets-tab"
      class="space-y-6"
      phx-hook="SettingsNavigation"
      data-settings-locations="{}"
    >
      <.panel
        title="Encrypted Credentials"
        subtitle="Referenced by name"
      >
        <:info label="About encrypted credentials">
          Store once, reference by name, and never render plaintext back.
          <.link href={Ixway.Docs.url("access#secrets")} target="_blank" class="link">How the vault works</.link>
        </:info>
        <:actions>
          <Controls.add_button
            id="secret-add"
            label="Add credential"
            click={JS.patch(Configure.tab_path("access", "secrets", secret: "new"))}
            disabled={!@can_manage_secrets}
          />
        </:actions>
        <%!-- drill: none — a credential is referenced by name from the topology, never by the ledger; no page lists what it served --%>
        <div id="operator-secrets">
          <p :if={@secrets == []} id="operator-secrets-empty" class="px-4 py-3 text-base-content/60">
            No stored credentials.
          </p>
          <.live_component
            :if={@secrets != []}
            module={IxwayWeb.DataTable}
            id="operator-secrets-table"
            rows={@secrets}
            row_id={& &1.name}
          >
            <:col :let={secret} label="Name" sort={:name} class="font-mono text-xs">
              <span id={"secret-#{secret.name}"}>{secret.name}</span>
            </:col>
            <:col :let={secret} label="Purpose" field={:purpose} sort={&purpose_label(&1.purpose)}>
              <span class="badge badge-ghost badge-sm">{purpose_label(secret.purpose)}</span>
            </:col>
            <:col :let={secret} label="Last replaced" sort={:updated_at} class="font-mono text-xs">
              {format_at(secret.updated_at)}
            </:col>
            <:col :let={secret} label="Actions" align="right" width={72}>
              <Controls.row_menu
                id={"secret-#{secret.name}-menu"}
                label={"Actions for credential #{secret.name}"}
              >
                <:item
                  id={"secret-#{secret.name}-menu-replace"}
                  label="Replace…"
                  icon="hero-arrow-path"
                  click={JS.patch(Configure.tab_path("access", "secrets", secret: secret.name))}
                  disabled={!@can_manage_secrets}
                />
                <:item
                  id={"secret-#{secret.name}-menu-delete"}
                  label="Delete credential"
                  icon="hero-trash"
                  click="delete_secret"
                  values={%{name: secret.name}}
                  disabled={!@can_manage_secrets}
                  danger
                  confirm={"Delete #{secret.name}? Referenced credentials must be removed from topology first."}
                />
              </Controls.row_menu>
            </:col>
          </.live_component>
        </div>
      </.panel>

      <.secret_editor
        :if={@secret_editing}
        editing={@secret_editing}
        secret_form={@secret_form}
        flash={@flash}
        can_manage_secrets={@can_manage_secrets}
      />
    </div>
    """
  end

  attr :editing, :any, required: true
  attr :secret_form, :any, required: true
  attr :flash, :map, required: true
  attr :can_manage_secrets, :boolean, required: true

  # Add or replace one credential. Replacing fixes the reference name and
  # keeps the purpose, so it asks only for the new value. Neither ever shows
  # the stored plaintext.
  defp secret_editor(assigns) do
    ~H"""
    <.editor_surface
      id="secret-editor"
      title={if @editing == :new, do: "Add a Credential", else: "Replace " <> @editing.name}
      subtitle="Encrypted at rest, never shown again"
      cancel={JS.patch(Configure.tab_path("access", "secrets"))}
      error={@flash["error"]}
      narrow
    >
      <.form for={@secret_form} id="secret-form" phx-submit="save_secret" class="space-y-2">
        <%= if @editing == :new do %>
          <.input
            field={@secret_form[:name]}
            label="Reference name"
            placeholder="anthropic-primary"
            required
          />
          <.input
            field={@secret_form[:purpose]}
            type="select"
            label="Purpose"
            options={purpose_options()}
          />
        <% else %>
          <input type="hidden" name={@secret_form[:name].name} value={@editing.name} />
          <input type="hidden" name={@secret_form[:purpose].name} value={@editing.purpose} />
          <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-sm">
            <dt class="text-base-content/60">Reference name</dt>
            <dd id="secret-editor-name" class="font-mono">{@editing.name}</dd>
            <dt class="text-base-content/60">Purpose</dt>
            <dd id="secret-editor-purpose">{purpose_label(@editing.purpose)}</dd>
          </dl>
        <% end %>
        <.input
          field={@secret_form[:credential]}
          type="password"
          label={if @editing == :new, do: "Credential", else: "New credential"}
          autocomplete="new-password"
          value=""
          required
        />
        <p class="text-xs text-base-content/60">
          <.link href={Ixway.Docs.url("access#secrets")} target="_blank" class="link">How the vault works</.link>
        </p>
        <div data-editor-actions>
          <.button variant="primary" disabled={!@can_manage_secrets}>
            {if @editing == :new, do: "Store credential", else: "Replace credential"}
          </.button>
        </div>
      </.form>
    </.editor_surface>
    """
  end

  defp mint_key(socket, params, status) do
    attrs =
      %{
        name: params["name"],
        # Absent when New key capture locks the box: the setting decides.
        raw_capture: capture_param(params["raw_capture"]),
        privacy_mode: params["privacy_mode"] == "true",
        status: status
      }
      |> put_budget(params)
      |> put_limits(params)
      |> put_default_intent(params)
      |> Map.put(
        :allowed_intents,
        if(params["scope"] == "profiles", do: Map.get(params, "allowed_intents", []), else: nil)
      )

    case Admin.create_key(socket.assigns.current_scope, attrs) do
      {:ok, key, token} ->
        {:noreply,
         socket
         |> assign(:minted, minted(key, token))
         |> assign(key_form: to_form(%{}, as: :key), mint_open: false)
         |> show_minted_key(key)
         |> load()}

      {:error, %Ecto.Changeset{} = changeset} ->
        # Field errors sit under the field they concern — a budget whose
        # window was left at "No budget" is refused beside the Window select,
        # not only in a flash that is gone by the time the reader looks.
        errors = Enum.map(changeset.errors, &mint_error/1)

        {:noreply,
         socket
         |> put_flash(:error, mint_error_summary(errors))
         |> assign(:key_form, to_form(params, as: :key, errors: errors, action: :insert))}

      {:error, _refused} ->
        {:noreply, put_flash(socket, :error, "Key not created: outside your permissions.")}
    end
  end

  defp show_minted_key(socket, %{status: "qualified"}) do
    socket
    |> assign(:key_status, ["qualified"])
    |> push_patch(to: Configure.tab_path("access", "credentials", keys: "qualified"))
  end

  defp show_minted_key(socket, _key),
    do: push_patch(socket, to: keys_path(socket.assigns.key_status))

  defp credential_status(socket, params) do
    case params["status"] do
      status when status in [nil, "active"] ->
        {:ok, "active"}

      "qualified" ->
        with :ok <- Control.owner(socket.assigns.current_scope), do: {:ok, "qualified"}

      _ ->
        {:error, :invalid_credential_status}
    end
  end

  @doc "Answers one of `events/0`."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("mint", %{"key" => %{"scope" => "profiles"} = params}, socket)
      when not is_map_key(params, "allowed_intents") or
             :erlang.map_get("allowed_intents", params) == [] do
    {:noreply,
     socket
     |> assign(:key_form, to_form(params, as: :key))
     |> put_flash(:error, "Choose at least one allowed routing profile.")}
  end

  def handle_event("mint", %{"key" => params}, socket) when is_map(params) do
    case credential_status(socket, params) do
      {:ok, status} ->
        mint_key(socket, params, status)

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Key not created: that authority is unavailable.")}
    end
  end

  def handle_event(
        "minted_view",
        _params,
        %{assigns: %{minted: %{status: "qualified"}}} = socket
      ),
      do: {:noreply, socket}

  def handle_event("minted_view", params, socket) do
    minted =
      case socket.assigns.minted do
        nil ->
          nil

        minted ->
          %{
            minted
            | dialect:
                if(params["dialect"] in @minted_dialects,
                  do: params["dialect"],
                  else: minted.dialect
                ),
              login: if(params["login"] == "client", do: :client, else: :gateway)
          }
      end

    {:noreply, assign(socket, :minted, minted)}
  end

  def handle_event("update_key", %{"key_edit" => params}, socket) when is_map(params) do
    attrs =
      %{
        default_intent: blank_to_nil(params["default_intent"]),
        expected_version: Save.edit_version(params["revision"]),
        allowed_intents:
          if(params["scope"] == "profiles", do: Map.get(params, "allowed_intents", []), else: nil)
      }
      |> put_edited(params)

    case Admin.update_key(socket.assigns.current_scope, params["name"], attrs) do
      {:ok, key} ->
        {:noreply,
         socket
         |> load_keys()
         |> put_flash(:info, "Saved #{key.name}.")
         |> push_patch(to: keys_path(socket.assigns.key_status))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, setup_error(reason))}
    end
  end

  def handle_event("dismiss_minted", _params, socket) do
    # The only copy leaves the screen here. There is no recovery path, and
    # that is the design rather than an omission.
    {:noreply, assign(socket, :minted, nil)}
  end

  def handle_event("revoke", %{"id" => id, "revision" => revision}, socket) do
    scope = socket.assigns.current_scope

    with %{name: name} <- Enum.find(Admin.list_keys(scope), &(&1.id == id)),
         {:ok, _} <- Keys.revoke_key(scope, name, revision) do
      {:noreply, socket |> put_flash(:info, "Revoked #{name}.") |> load()}
    else
      {:error, :stale_version} ->
        {:noreply,
         socket
         |> load()
         |> put_flash(:error, "This key changed. Review it again before revoking it.")}

      _ ->
        {:noreply, put_flash(socket, :error, "That key is outside your permissions.")}
    end
  end

  def handle_event("revoke", _params, socket),
    do: {:noreply, put_flash(socket, :error, "Review the current key before revoking it.")}

  def handle_event("filter_keys", %{"key_filter" => params}, socket) do
    {:noreply, push_patch(socket, to: keys_path(filter_status(params["status"])))}
  end

  def handle_event("save_secret", %{"secret" => params}, socket) when is_map(params) do
    case Admin.put_secret(socket.assigns.current_scope, params, "access_live") do
      {:ok, secret} ->
        {:noreply,
         socket
         |> put_flash(:info, "Stored #{secret.name}; its plaintext will not be shown again.")
         |> assign(:secret_form, to_form(%{}, as: :secret))
         |> load()
         |> push_patch(to: Configure.tab_path("access", "secrets"))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         put_flash(socket, :error, "Could not store credential: #{Save.errors(changeset)}")}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not store credential: #{Save.describe_failure(reason)}."
         )}
    end
  end

  def handle_event("delete_secret", %{"name" => name}, socket) do
    case Admin.delete_secret(socket.assigns.current_scope, name, "access_live") do
      {:ok, _secret} ->
        {:noreply, socket |> put_flash(:info, "Deleted credential #{name}.") |> load()}

      {:error, :in_use} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "#{name} is still referenced by the effective gateway topology."
         )}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "No such credential.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not delete #{name}: #{Save.describe_failure(reason)}.")}
    end
  end

  def handle_event(_event, _params, socket),
    do: {:noreply, put_flash(socket, :error, "This action contains invalid values.")}

  @doc """
  A key or vault change published anywhere: re-read the list. `:minted` is
  untouched on purpose — the token is shown once and the refresh path must
  never be one that could learn to clear it.
  """
  @spec handle_info(message :: term(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_info({Keys, _origin, _message}, socket), do: {:noreply, load_keys(socket)}

  def handle_info({Secrets, _origin, {:changed, _name}}, socket) do
    secrets = if secrets?(socket.assigns.current_scope), do: Secrets.list(), else: []
    {:noreply, assign(socket, :secrets, secrets)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # ADR-0065's per-key seed, for the rows' Workforce drill. One mapping
  # load per page load, never per row.
  defp key_principals(mapping) do
    Enum.reduce(mapping.identities, %{}, fn
      {{nil, "virtual_key", key_id}, principal_id}, acc -> Map.put(acc, key_id, principal_id)
      _other, acc -> acc
    end)
  end

  # The ledger by this key, over its default week.
  defp key_requests_href(key) do
    Drill.to(
      {:requests, Filter.put(Filter.new(:requests), {:key, :eq, key.name})},
      %{via: :settings}
    )
  end

  defp filter_status(raw) do
    raw |> IxwayWeb.TableFilters.values() |> Enum.filter(&(&1 in ~w(active qualified revoked)))
  end

  # The Credentials tab's address with its filter kept, and a dialog's
  # parameter when one is opening.
  defp keys_path(status, extra \\ []),
    do:
      Configure.tab_path(
        "access",
        "credentials",
        [keys: IxwayWeb.TableFilters.compact(status) || "all"] ++ extra
      )

  # --- the routing profile column -------------------------------------------

  # The profile a plain model name on this key goes to, and where it comes
  # from when the key does not set it: the request path's own answer
  # (`RoutingPolicy.default_for/1`, an ETS read), so the column reads no
  # table per row. `units` is the page's one mapping read.
  defp profile_column(key, units) do
    case RoutingPolicy.default_for(effective(key)) do
      :none -> :requested
      {:ok, %{level: :key_default_intent, intent: intent}} -> {intent, nil}
      {:ok, %{intent: intent} = default} -> {intent, column_source(default, key, units)}
    end
  end

  defp column_source(%{level: level, policy: policy}, key, units) do
    source = column_level(level, policy || %{}, key, units)
    if policy && policy[:override], do: source <> ", enforced", else: source
  end

  defp column_level(:unit_default_intent, policy, _key, units) do
    case units[policy[:unit_id]] do
      %{name: name, kind: kind} -> "from #{unit_kind(kind)} #{name}"
      nil -> "from unit #{policy[:unit_path] || "default"}"
    end
  end

  defp column_level(:principal_default_intent, _policy, _key, _units), do: "from its person"

  defp column_level(:project_default_intent, _policy, key, _units) do
    case loaded_project(key) do
      %{name: name} -> "from project #{name}"
      nil -> "from its project"
    end
  end

  defp unit_kind("org"), do: "organization"
  defp unit_kind(kind) when kind in ~w(department team), do: kind
  defp unit_kind(_custom), do: "unit"

  defp revoke_confirmation(key) do
    custodian =
      case key do
        %{custody_kind: "personal", owner_user: %{email: email}} -> email
        %{custody_kind: "service", service_custodian_user: %{email: email}} -> email
        %{custody_kind: "legacy"} -> "Legacy credential"
        %{custody_kind: "system"} -> "Deployment-managed"
        _ -> "Responsible person unavailable"
      end

    project = if key.project, do: key.project.name, else: "Unavailable"

    "Permanently revoke inference key #{key.name} (#{key.id})? Project: #{project}. Assignment: #{custodian}. New requests will be refused. Existing requests may finish."
  end

  defp key_status_label(%{status: "qualified"}), do: "Local workflow"
  defp key_status_label(%{status: status}), do: String.capitalize(status)

  defp capture_label(%{raw_capture: true}), do: "on"
  defp capture_label(_key), do: "off"

  defp profile_count([_one]), do: "1 profile"
  defp profile_count(profiles), do: "#{length(profiles)} profiles"

  # The edit dialog's limit fields, put only when the form sent them, so an
  # event carrying routing alone leaves the limits as they are.
  defp put_edited(attrs, params) do
    attrs =
      for field <- ~w(budget_usd budget_window rpm_limit tpm_limit)a,
          Map.has_key?(params, Atom.to_string(field)),
          into: attrs,
          do: {field, blank_to_nil(params[Atom.to_string(field)])}

    attrs =
      if Map.has_key?(params, "raw_capture"),
        do: Map.put(attrs, :raw_capture, params["raw_capture"] == "true"),
        else: attrs

    attrs =
      if Map.has_key?(params, "privacy_mode"),
        do: Map.put(attrs, :privacy_mode, params["privacy_mode"] == "true"),
        else: attrs

    # Rendered only for gateway authority; the context rechecks it.
    if Map.has_key?(params, "policy_override"),
      do: Map.put(attrs, :policy_override, params["policy_override"] == "true"),
      else: attrs
  end

  # --- the vault -------------------------------------------------------------

  @purposes [{"provider", "provider"}, {"export", "trace export"}, {"webhook", "webhook"}]

  defp purpose_options, do: Enum.map(@purposes, fn {value, label} -> {label, value} end)

  defp purpose_label(purpose) do
    case List.keyfind(@purposes, purpose, 0) do
      {_value, label} -> label
      nil -> purpose
    end
  end

  # A new key stores bodies unless someone chooses otherwise (ADR-0279's
  # default, ADR-0280's opt-out).
  # New key capture (`Ixway.Gateway.NewKeyCapture`) may lock it on or off.
  defp new_key_form, do: to_form(%{"raw_capture" => to_string(NewKeyCapture.default())}, as: :key)

  defp capture_lock do
    policy = NewKeyCapture.policy()
    if NewKeyCapture.locked?(policy), do: policy
  end

  defp capture_param(nil), do: nil
  defp capture_param(value), do: value == "true"

  # --- minting ---------------------------------------------------------------

  # Both halves go through whenever either is set, so `Key`'s pairing check
  # sees an amount typed with the window left at "No budget" and refuses it.
  # Dropping the pair here instead minted an uncapped key under a success
  # banner, which is the one outcome an operator typing a budget never wants.
  defp put_budget(attrs, params) do
    budget = blank_to_nil(params["budget_usd"])
    window = blank_to_nil(params["budget_window"])

    if is_nil(budget) and is_nil(window),
      do: attrs,
      else: Map.merge(attrs, %{budget_usd: budget, budget_window: window})
  end

  # What the mint result needs to render its configuration: the token once,
  # the profile the client names (when the key has one), the budget as
  # minted so the banner says whether it is capped, and which configuration
  # tab is showing.
  defp minted(key, token) do
    %{
      name: key.name,
      status: key.status,
      token: token,
      profile: key.default_intent,
      budget_usd: key.budget_usd,
      budget_window: key.budget_window,
      dialect: "anthropic",
      login: :gateway
    }
  end

  defp minted_configuration(minted) do
    Harness.key_configuration(%{
      base_url: IxwayWeb.Endpoint.url(),
      token: minted.token,
      model: minted.profile,
      login: minted.login
    })
  end

  defp minted_dialect_label("anthropic"), do: "Claude Code"
  defp minted_dialect_label("openai_chat"), do: "OpenAI SDKs"
  defp minted_dialect_label("responses"), do: "Codex"

  defp budget_summary(nil, _window), do: "No budget: this key is uncapped."

  defp budget_summary(budget, window),
    do: "Budget: #{IxwayWeb.Metric.money(budget)} per #{window_noun(window)} (soft limit)."

  defp window_noun("daily"), do: "day"
  defp window_noun("weekly"), do: "week"
  defp window_noun("monthly"), do: "month"
  defp window_noun(other), do: other

  defp window_label("daily"), do: "Daily"
  defp window_label("weekly"), do: "Weekly"
  defp window_label("monthly"), do: "Monthly"
  defp window_label(other), do: other

  # The mint form's own words for `Key`'s changeset messages, which name
  # columns ("required when budget_usd is set") rather than fields.
  defp mint_error({:budget_window, {"required when budget_usd is set", opts}}),
    do: {:budget_window, {"choose a window for this budget", opts}}

  defp mint_error({:budget_usd, {"required when budget_window is set", opts}}),
    do: {:budget_usd, {"enter an amount for this window, or choose No budget", opts}}

  defp mint_error({:budget_usd, {"is invalid", opts}}),
    do: {:budget_usd, {"enter an amount in US dollars, such as 25.00", opts}}

  defp mint_error(error), do: error

  @mint_fields ~w(name budget_usd budget_window rpm_limit tpm_limit default_intent)a

  defp mint_error_summary(errors) do
    if Enum.all?(errors, fn {field, _} -> field in @mint_fields end),
      do: "Key not created. Fix the highlighted fields below.",
      else: "Key not created: " <> Save.describe_errors(errors)
  end

  # Recorded spend against each listed key's declared budget, by key id —
  # the Spend burn-down's own reading (`Observe.Spend.burndown/1`), so the
  # two screens cannot disagree. Nothing on the request path.
  defp key_budgets(ids) do
    for budget <- Spend.burndown(),
        MapSet.member?(ids, budget.key_id),
        into: %{},
        do: {budget.key_id, budget}
  end

  defp put_limits(attrs, params) do
    attrs
    |> put_optional_integer(:rpm_limit, params["rpm_limit"])
    |> put_optional_integer(:tpm_limit, params["tpm_limit"])
  end

  defp put_optional_integer(attrs, _key, value) when value in [nil, ""], do: attrs
  defp put_optional_integer(attrs, key, value), do: Map.put(attrs, key, value)

  defp setup_error(%Ecto.Changeset{} = changeset),
    do: "Could not save: " <> Save.describe_errors(changeset.errors)

  defp setup_error({:credential_policy_exceeded, violations}),
    do: "Could not save. " <> IxwayWeb.CredentialPolicy.message(violations)

  defp setup_error(_reason), do: "Could not save. Check the configuration and try again."

  # Left off the attrs entirely when blank, so the column stays null rather
  # than holding an empty string no intent can ever match.
  defp put_default_intent(attrs, %{"default_intent" => name}) when name not in [nil, ""],
    do: Map.put(attrs, :default_intent, name)

  defp put_default_intent(attrs, _params), do: attrs

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp format_at(nil), do: nil
  defp format_at(%DateTime{} = at), do: TimeText.display(at, :minute)
end
