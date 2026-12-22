defmodule IxwayWeb.Configure.ProvidersArea.Subscriptions do
  @moduledoc "Managed subscription connection forms, quota readings and account policy controls."

  use IxwayWeb, :html

  import IxwayWeb.ChatGPTConnectionComponents
  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Gateway.Backend
  alias Ixway.Harness
  alias IxwayWeb.Configure
  alias IxwayWeb.TimeText

  @codex_browser_login ~S"""
  ixway_codex_login_dir="$(mktemp -d)" &&
  env CODEX_HOME="$ixway_codex_login_dir" codex \
    -c 'cli_auth_credentials_store="file"' login &&
  printf '\nSelect this file in Ixway:\n%s/auth.json\n' "$ixway_codex_login_dir"
  """

  @codex_device_login String.replace(@codex_browser_login, " login &&", " login --device-auth &&")

  attr :backends, :list, required: true
  attr :can_manage_configuration, :boolean, required: true
  attr :codex_accounts, :list, required: true
  attr :codex_form, :any, required: true
  attr :codex_import, :any, required: true
  attr :codex_login, :any, required: true
  attr :codex_minted, :any, required: true
  attr :codex_model_options, :list, required: true
  attr :codex_reconnect, :any, required: true
  attr :current_scope, :any, required: true
  attr :draft, :map, required: true
  attr :keys, :list, required: true
  attr :settings_return_to, :any, required: true
  attr :uploads, :map, required: true

  @doc "Shows managed Codex accounts and stages connection and policy choices."
  @spec managed_subscriptions(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def managed_subscriptions(assigns) do
    assigns =
      assign(assigns,
        codex_browser_login: @codex_browser_login,
        codex_device_login: @codex_device_login,
        codex_reconnect_count:
          Enum.count(assigns.codex_accounts, &(&1.state == "reauth_required"))
      )

    ~H"""
    <details
      id="managed-subscriptions"
      open
      data-open-key={@codex_reconnect && @codex_reconnect.id}
      class="rounded-box border border-base-300"
    >
      <summary class="cursor-pointer px-4 py-3 text-sm font-medium">
        ChatGPT connections · {length(@codex_accounts)} accounts
        <span :if={@codex_reconnect_count > 0} class="badge badge-warning badge-sm ml-2">
          {@codex_reconnect_count} need ChatGPT sign-in
        </span>
      </summary>
      <.panel
        title="ChatGPT Connections"
        subtitle="Your ChatGPT accounts"
      >
        <:info label="About ChatGPT connections">
          Your ChatGPT accounts, available to the keys and models you allow.
        </:info>
        <div class="space-y-4 p-4">
          <p id="codex-trust" class="text-sm text-muted">
            ixway renews each login automatically. Only explicitly allowed keys and models can use it.
          </p>
          <details id="codex-connection-details" class="text-sm">
            <summary class="cursor-pointer text-muted">
              Usage, renewal and account controls
            </summary>
            <div class="mt-2 space-y-2 text-muted">
              <p>
                <strong>Pause</strong>
                stops new requests. <strong>Remove</strong>
                deletes Ixway’s copy of the login. Claude subscriptions cannot be pooled. Check your account’s terms.
                <.link
                  href={Ixway.Docs.url("providers-and-models#chatgpt-connections")}
                  target="_blank"
                  class="link"
                >
                  ChatGPT connections
                </.link>
              </p>
            </div>
          </details>
          <div
            :for={account <- @codex_accounts}
            id={"codex-account-#{account.id}"}
            class="rounded-box border border-base-300 p-3 space-y-2"
          >
            <div class="flex flex-wrap items-center gap-2">
              <strong>{account.label}</strong>
              <span
                id={"codex-account-#{account.id}-state"}
                class={["badge badge-sm", codex_state_class(account.state)]}
              >
                {codex_state_label(account.state)}
              </span>
            </div>
            <div :if={account.state == "reauth_required"} class="text-sm text-base-content/70">
              <p>ChatGPT needs a fresh sign-in before this account can serve requests.</p>
              <p class="text-xs">
                Reconnect it below; its routing and account policy stay in place.
              </p>
            </div>
            <%= if failure = codex_account_failure(account) do %>
              <p id={"codex-account-#{account.id}-failure"} class="text-xs text-warning">
                {codex_failure_text(failure, account.state)}
              </p>
            <% end %>
            <.account_health account={account} />
            <details id={"codex-account-#{account.id}-details"}>
              <summary class="cursor-pointer text-sm text-muted">
                Account and usage details
              </summary>
              <div class="mt-2 space-y-2">
                <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-0.5 text-xs">
                  <dt class="text-base-content/65">Plan</dt>
                  <dd>{account.quota["plan_type"] || "not yet verified"}</dd>
                  <dt class="text-base-content/65">Quota checked</dt>
                  <dd>{format_epoch(account.checked_at) || "not yet"}</dd>
                  <dt class="text-base-content/65">Models checked</dt>
                  <dd>
                    {format_epoch(account.models_checked_at) || "not yet"} · {model_count(
                      account.available_models || []
                    )} visible to this account
                  </dd>
                  <%= if account.checked_at do %>
                    <%= for {window, index} <- Enum.with_index(Map.get(account.quota, "windows", []), 1) do %>
                      <dt class="text-base-content/65">{quota_window_name(window, index)}</dt>
                      <dd>
                        {used_percent(window["used_percent"])} used · resets {format_epoch(
                          window["reset_at"]
                        ) ||
                          "—"}
                      </dd>
                    <% end %>
                  <% end %>
                </dl>
                <details class="text-xs text-base-content/60">
                  <summary class="cursor-pointer">Account ID</summary>
                  <code class="select-all">{account.id}</code>
                </details>
                <p :if={map_size(account.last_sync_error) > 0} class="text-xs text-muted">
                  Last check: {account.last_sync_error["operation"]} · {account.last_sync_error[
                    "code"
                  ]} · {format_epoch(account.last_sync_error["failed_at"]) || "—"}
                </p>
              </div>
            </details>
            <div class="flex flex-wrap gap-2">
              <.link
                id={"codex-account-#{account.id}-reconnect"}
                patch={
                        reconnect_path(account.id) <> "#codex-device-login"
                      }
                phx-click={JS.set_attribute({"open", ""}, to: "#managed-subscriptions")}
                class="btn btn-xs"
              >
                {if account.state in ["reauth_required", "revoked"],
                  do: "Reconnect ChatGPT",
                  else: "Replace ChatGPT login"}
              </.link>
              <button
                :for={action <- codex_actions(account.state)}
                id={"codex-account-#{account.id}-#{action}"}
                class={["btn btn-xs", action == "revoke" && "btn-ghost text-error"]}
                phx-click="codex_transition"
                disabled={!@can_manage_configuration}
                phx-value-id={account.id}
                phx-value-action={action}
                data-confirm={codex_action_confirm(action, account.label)}
              >{codex_action_label(action)}</button>
            </div>
            <%!-- An imported account is a credential, not a route. Until
                        its backend is in the topology nothing dispatches to it,
                        and the request answers "backend credentials are not
                        configured" from whichever connection it did reach. --%>
            <div
              :if={not codex_backend_attached?(account, @backends)}
              id={"codex-unrouted-#{account.id}"}
              class="alert alert-warning alert-soft items-start"
            >
              <div class="text-sm">
                <p class="font-semibold">Nothing routes to this account yet</p>
                <p class="text-xs">
                  Login saved. Until you attach a backend, requests for these models go elsewhere.
                </p>
              </div>
              <button
                class="btn btn-sm btn-primary"
                phx-click="attach_codex_backend"
                disabled={!@can_manage_configuration}
                phx-value-id={account.id}
              >
                Add to the gateway
              </button>
            </div>
            <details
              :if={
                codex_backend_attached?(account, @backends) and
                  account.state not in ["reauth_required", "revoked"]
              }
              id={"codex-next-step-#{account.id}"}
              class="space-y-2 rounded-box border border-base-300 bg-base-200/40 p-3 text-sm"
            >
              <summary class="cursor-pointer font-semibold">Client setup</summary>
              <p :if={codex_key_names(account, @keys) != []} class="text-xs">
                Choose an allowed key (<strong>{Enum.join(codex_key_names(account, @keys), ", ")}</strong>).
                Set <code>{Harness.key_env()}</code>
                to its token. Codex sends that token and Ixway handles sign-in.
                Add this configuration to <code>~/.codex/config.toml</code>.
              </p>
              <p :if={codex_key_names(account, @keys) == []} class="text-xs">
                Allow an active key under “Edit account policy” before using this configuration.
              </p>
              <.copy_block
                id={"codex-configuration-#{account.id}"}
                value={codex_configuration(account)}
                label="Codex configuration"
              />
            </details>
            <details id={"codex-backend-#{account.id}"}>
              <summary class="cursor-pointer text-sm">Routing details</summary>
              <div class="mt-2 space-y-2 text-xs">
                <p :if={codex_backend_attached?(account, @backends)}>
                  Ixway tries this account before any Codex connection that uses the
                  harness's own login.
                  <.link
                    navigate={Configure.tab_path("instance", "topology") <> "#setting-gateway-topology"}
                    class="link"
                  >
                    Edit it in Providers &amp; Models
                  </.link>
                </p>
                <p>
                  Pin sessions to keep conversations on this account. Use a separate unpinned profile for batches.
                  <.link
                    navigate={Configure.tab_path("routing", "profiles") <> "#routing-profile-setup"}
                    class="link"
                  >
                    Set up routing profiles
                  </.link>
                </p>
                <pre class="overflow-x-auto">{Jason.encode!(CodexAccounts.backend(account), pretty: true)}</pre>
              </div>
            </details>
            <details id={"codex-policy-open-#{account.id}"}>
              <summary class="cursor-pointer text-sm">Edit account policy</summary>
              <.form
                for={codex_policy_form(account)}
                id={"codex-policy-#{account.id}"}
                phx-submit="codex_policy"
                class="space-y-2"
              >
                <input type="hidden" name="account[id]" value={account.id} />
                <.codex_policy_fields
                  form={codex_policy_form(account)}
                  name="account"
                  keys={codex_key_options(@keys)}
                  models={Enum.uniq(@codex_model_options ++ (account.policy["models"] || []))}
                  selected_models={account.policy["models"] || []}
                  selected_keys={account.policy["key_ids"] || []}
                  id_prefix={"codex-policy-#{account.id}"}
                />
                <.button disabled={!@can_manage_configuration}>Save policy</.button>
              </.form>
            </details>
          </div>
          <.device_login
            login={@codex_login || if(codex_ready?(@codex_import), do: %{status: :review})}
            account={@codex_reconnect}
            can_manage={@can_manage_configuration}
          />
          <.form
            for={@codex_form}
            id="codex-import-form"
            phx-submit="import_codex"
            phx-change="validate_codex"
            class="space-y-3"
          >
            <details id="codex-advanced-import" class="text-sm">
              <summary
                id="codex-auth-help"
                class="cursor-pointer text-muted"
                title="Import a dedicated Codex auth.json when device sign-in is unavailable."
              >
                Advanced: import a login file
              </summary>
              <div class="mt-3 space-y-3">
                <p class="text-sm text-muted">
                  Use a dedicated login. ixway becomes its refresh owner when you save.
                </p>
                <div
                  class="rounded-box border border-dashed border-base-300 p-3"
                  phx-drop-target={@uploads.codex_auth.ref}
                >
                  <.live_file_input
                    upload={@uploads.codex_auth}
                    disabled={!@can_manage_configuration}
                    aria-describedby={if !@can_manage_configuration, do: "settings-reauthenticate"}
                  />
                  <p class="mt-2 text-xs text-muted">
                    Choose the complete auth.json or drop it here.
                  </p>
                </div>
                <p :for={error <- upload_errors(@uploads.codex_auth)} class="text-sm text-error">
                  {codex_upload_error(error)}
                </p>
                <details id="codex-auth-instructions" class="text-sm">
                  <summary class="cursor-pointer text-muted">
                    Create a dedicated login file
                  </summary>
                  <div id="codex-auth-help-content" class="mt-2 space-y-3">
                    <p>
                      A private temporary Codex home keeps your usual CLI and IDE login intact.
                    </p>
                    <.copy_block
                      id="codex-fresh-login-browser"
                      value={@codex_browser_login}
                      label="Dedicated browser sign-in command"
                    />
                    <p>
                      Choose <code>auth.json</code>
                      at the printed path. On macOS, press <kbd>Command–Shift–G</kbd>
                      in the file picker.
                    </p>
                    <details id="codex-device-login-instructions">
                      <summary class="cursor-pointer">Headless sign-in command</summary>
                      <p>
                        Enable device-code sign-in in ChatGPT security settings or workspace permissions.
                      </p>
                      <.copy_block
                        id="codex-fresh-login-device"
                        value={@codex_device_login}
                        label="Dedicated device sign-in command"
                      />
                    </details>
                    <p>
                      <strong>Treat the file like a password.</strong>
                      Delete the temporary folder after saving successfully. Keep this dedicated login away from other clients.
                    </p>
                    <a
                      href="https://learn.chatgpt.com/docs/auth"
                      target="_blank"
                      rel="noopener noreferrer"
                      class="link"
                    >Codex sign-in documentation</a>
                  </div>
                </details>
              </div>
            </details>
            <%= case @codex_import do %>
              <% %{summary: summary, filename: filename} -> %>
                <div id="codex-login-preview" class="alert alert-success alert-soft items-start">
                  <div class="text-sm">
                    <p class="font-semibold">{filename} · ChatGPT {summary.plan_type} plan</p>
                    <p class="font-mono text-xs break-all">{summary.provider_account_id}</p>
                    <p :if={summary.expired?} class="text-xs">
                      Expired access token · ixway will refresh it after import.
                    </p>
                  </div>
                  <button
                    type="button"
                    phx-click="clear_codex_login"
                    class="btn btn-ghost btn-xs"
                  >Clear</button>
                </div>
              <% %{error: error, filename: filename} -> %>
                <p id="codex-login-preview" role="alert" class="text-sm text-error">
                  {filename} cannot be used: {error}
                </p>
              <% _ -> %>
                <span id="codex-login-preview"></span>
            <% end %>
            <%!-- Once the account is connected the policy fields are gone, but a
                 key made here may still be uncopied. --%>
            <.codex_minted_key
              :if={!codex_ready?(@codex_import)}
              minted={@codex_minted}
              id_prefix="codex-import"
            />
            <div :if={codex_ready?(@codex_import)} class="space-y-3">
              <.input
                :if={!@codex_reconnect}
                field={@codex_form[:label]}
                label="Account label"
                required
              />
              <.input
                :if={!@codex_reconnect}
                field={@codex_form[:contributor_user_id]}
                label="Contributor's local user ID (blank means you)"
                placeholder="Local user UUID"
              />
              <p :if={!@codex_reconnect} class="text-xs text-base-content/70">
                Custody cannot be reassigned.
                <.info label="About contributor custody">
                  Record the person contributing this login. That person can permanently withdraw it
                  under Keys &amp; connections. This does not verify provider ownership.
                </.info>
              </p>
              <.codex_policy_fields
                :if={!@codex_reconnect}
                form={@codex_form}
                name="codex"
                keys={codex_key_options(@keys)}
                models={@codex_model_options}
                selected_models={codex_selected(@codex_form.params, "models")}
                selected_keys={codex_selected(@codex_form.params, "key_ids")}
                id_prefix="codex-import"
                bulk
                mint
                minted={@codex_minted}
              />
              <input
                :if={@codex_login && @codex_login.status == :review}
                type="hidden"
                name="codex[ownership_confirmed]"
                value="true"
              />
              <.input
                :if={!@codex_login || @codex_login.status != :review}
                field={@codex_form[:ownership_confirmed]}
                type="checkbox"
                label="I am authorized to use this account and transfer refresh ownership to ixway"
              />
              <.button
                id="codex-login-save"
                variant="primary"
                disabled={!@can_manage_configuration or Map.has_key?(@draft, "codex:new-key")}
              >
                {if @codex_reconnect, do: "Save fresh ChatGPT login", else: "Connect account"}
              </.button>
            </div>
          </.form>
        </div>
      </.panel>
    </details>
    """
  end

  # Unchecked boxes are simply absent from a form submission, so a missing key
  # means "none selected" rather than "unchanged".
  @doc "Reads checkbox selections from a form, with absent fields representing an empty selection."
  @spec codex_selected(params :: map(), key :: String.t()) :: list()
  def codex_selected(params, key), do: params |> Map.get(key, []) |> List.wrap()

  defp codex_policy_form(account) do
    policy = account.policy

    to_form(
      %{
        "id" => account.id,
        "model_selection" => Map.get(policy, "model_selection", "selected"),
        "extra_models" => "",
        "purchased_credit_key_ids" => Map.get(policy, "purchased_credit_key_ids", []),
        "purchased_credit_models" =>
          Enum.join(Map.get(policy, "purchased_credit_models", []), ", "),
        "foreground_reserve_percent" => to_string(policy["foreground_reserve_percent"] || 20),
        "marginal_usd_per_request" => codex_number_value(policy["marginal_usd_per_request"]),
        "scarcity_usd_per_request" => codex_number_value(policy["scarcity_usd_per_request"] || 0),
        "subscription_usd_per_month" => codex_number_value(policy["subscription_usd_per_month"])
      },
      as: :account
    )
  end

  defp codex_number_value(nil), do: ""
  defp codex_number_value(value), do: to_string(value)

  defp codex_key_options(keys), do: Enum.filter(keys, &(&1.status == "active"))

  @doc "Links to the providers area with a managed account selected for reconnection."
  @spec reconnect_path(id :: String.t()) :: String.t()
  def reconnect_path(id),
    do: Configure.tab_path("providers", nil, codex_account: id)

  # An account's lifecycle state in the reader's words. The stored values
  # are an internal state machine (`Ixway.Codex.Accounts`); "pending" in
  # particular means "no fresh quota reading", which is what it says here.
  defp codex_state_label("active"), do: "Active"
  defp codex_state_label("pending"), do: "Waiting for a quota check"
  defp codex_state_label("paused"), do: "Paused"
  defp codex_state_label("revoked"), do: "Revoked"
  defp codex_state_label("reauth_required"), do: "Needs a fresh login"
  defp codex_state_label(other), do: other |> String.replace("_", " ") |> String.capitalize()

  defp codex_state_class("active"), do: "badge-success"
  defp codex_state_class("paused"), do: "badge-warning"
  defp codex_state_class(state) when state in ["revoked", "reauth_required"], do: "badge-error"
  defp codex_state_class(_state), do: "badge-ghost"

  # Only the transitions `Accounts.transition/3` accepts from this state, so
  # no button exists to press into a refusal.
  defp codex_actions("paused"), do: ["resume", "revoke"]
  defp codex_actions("revoked"), do: []
  defp codex_actions("reauth_required"), do: ["revoke"]
  defp codex_actions(_state), do: ["pause", "revoke"]

  defp codex_action_label(action), do: String.capitalize(action)

  defp codex_action_confirm("pause", label),
    do: "Pause #{label}? New requests stop; requests already running finish."

  defp codex_action_confirm("resume", label),
    do: "Resume #{label}? It takes requests again after its next quota check."

  defp codex_action_confirm("revoke", label),
    do: "Revoke #{label}? Ixway erases its copy of the login; using it again means reimporting."

  defp codex_account_failure(%{last_sync_error: error}) when map_size(error) > 0,
    do: {:sync, error}

  defp codex_account_failure(account), do: CodexAccounts.last_failure(account)

  defp codex_failure_text({:sync, %{"recovery" => "configuration"}}, _state),
    do:
      "The provider rejected this connection’s configuration. Review the installed provider integration."

  defp codex_failure_text({:sync, %{"operation" => "credentials"}}, _state),
    do: "The stored login could not be read. Restore the encryption key or sign in again."

  defp codex_failure_text({:sync, %{"recovery" => "ambiguous"}}, _state),
    do: "Login renewal did not return a usable result. Sign in again to restore this connection."

  defp codex_failure_text({:sync, %{"recovery" => "reauth_required"}}, _state),
    do: "ChatGPT rejected this login’s renewal. Sign in again to restore this connection."

  defp codex_failure_text({:sync, %{"operation" => "refresh"}}, _state),
    do: "Login renewal is delayed. ixway retries automatically."

  defp codex_failure_text({:sync, _}, _state),
    do:
      "The usage check is delayed. ixway retries automatically; new requests wait for a fresh reading."

  defp codex_failure_text({:provider_status, status}, "reauth_required")
       when status in [401, 403],
       do: "OpenAI rejected this login (HTTP #{status}). Use Reconnect ChatGPT to replace it."

  defp codex_failure_text(failure, _state), do: codex_failure_text(failure)

  defp codex_failure_text({:provider_status, status}) when status in [401, 403],
    do:
      "OpenAI rejected this login on its last request (HTTP #{status}). Ixway will try to " <>
        "refresh it; if that fails, the account will ask for a fresh login."

  defp codex_failure_text({:provider_status, 429}),
    do:
      "OpenAI refused the last request for rate limits (HTTP 429). The account waits for a " <>
        "fresh quota reading before taking more."

  defp codex_failure_text({:provider_status, status}),
    do:
      "OpenAI was unavailable on the last request (HTTP #{status}). Ixway rechecks in the " <>
        "background."

  defp codex_failure_text({:check_failed, reason, at}) do
    when_text = if text = format_epoch(at), do: [" (", text, ")"], else: ""
    ["The last quota check failed", when_text, ": ", codex_check_reason(reason)]
  end

  defp codex_check_reason("upstream_unavailable"),
    do: "OpenAI could not be reached. Ixway retries in the background."

  defp codex_check_reason("unreadable_credentials"),
    do: "the stored login could not be read. Reimport the account."

  defp codex_check_reason(_unreadable_answer),
    do: "OpenAI's answer could not be read. Ixway retries in the background."

  # Codex quota windows arrive in slots whose meaning varies by plan, so the
  # name comes from the window's own length when the reading carries it.
  defp quota_window_name(%{"limit_window_seconds" => seconds}, _index)
       when is_integer(seconds) and seconds > 0 do
    cond do
      seconds == 604_800 -> "Weekly window"
      rem(seconds, 86_400) == 0 -> "#{div(seconds, 86_400)}-day window"
      rem(seconds, 3_600) == 0 -> "#{div(seconds, 3_600)}-hour window"
      true -> "#{div(seconds, 60)}-minute window"
    end
  end

  defp quota_window_name(_window, index), do: "Quota window #{index}"

  defp used_percent(value) when is_number(value),
    do: IxwayWeb.DashboardMetrics.percent(value / 100)

  defp used_percent(_value), do: "—"

  defp format_epoch(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> TimeText.display(at, :minute)
      {:error, _} -> nil
    end
  end

  defp format_epoch(_seconds), do: nil

  defp model_count([_one]), do: "1 model"
  defp model_count(models), do: "#{length(models)} models"

  defp codex_key_names(account, keys) do
    allowed = account.policy["key_ids"] || []

    for key <- keys, key.status == "active", key.id in allowed, do: key.name
  end

  # The configuration a Codex CLI needs to reach this account through the
  # gateway: the gateway holds the login, so Codex sends only its key. The
  # key itself is the operator's, and never on this page, so it is a
  # placeholder.
  defp codex_configuration(account) do
    Harness.key_configuration(%{
      base_url: IxwayWeb.Endpoint.url(),
      token: "ixk_…",
      model: List.first(account.policy["models"] || []),
      login: :gateway
    })["responses"]
  end

  defp codex_backend_attached?(account, backends),
    do: Enum.any?(backends, &(Backend.id(&1) == "codex-" <> account.id))

  @doc "Whether the in-process preview holds a login ready for the operator to submit."
  @spec codex_ready?(preview :: map() | nil) :: boolean()
  def codex_ready?(%{credentials: credentials}) when is_binary(credentials), do: true
  def codex_ready?(_import), do: false

  defp codex_upload_error(:too_large),
    do: "that file is larger than 64KB, which no Codex auth.json is."

  defp codex_upload_error(:not_accepted),
    do: "choose the .json login file itself."

  defp codex_upload_error(:too_many_files), do: "choose one file."
  defp codex_upload_error(_error), do: "the upload did not finish; choose the file again."

  # A key created from the connect form. Its token exists only in this
  # assign, so the panel stays until dismissed; connecting the account does
  # not clear it.
  attr :minted, :map, default: nil
  attr :id_prefix, :string, required: true

  defp codex_minted_key(assigns) do
    ~H"""
    <div
      :if={@minted}
      id={"#{@id_prefix}-new-key-minted"}
      role="status"
      class="space-y-2 rounded-box border border-base-300 p-3"
    >
      <div class="flex items-start justify-between gap-2">
        <p class="text-sm">
          Key “{@minted.name}” created.
          Copy it now; it is not shown again.
        </p>
        <button
          type="button"
          id={"#{@id_prefix}-new-key-dismiss"}
          phx-click="codex_dismiss_minted"
          class="btn btn-ghost btn-xs"
        >
          Done
        </button>
      </div>
      <.copy_block
        id={"#{@id_prefix}-new-key-token"}
        value={@minted.token}
        label="key"
        wrap
        secret
      />
    </div>
    """
  end

  # Shared by the import form and each account's editor: the two operator
  # decisions first, the declared economics folded away behind their defaults.
  # Both decisions are checkbox lists rather than a native multi-select — the
  # values are known, so nothing here should need typing or ctrl-clicking.
  attr :form, :map, required: true
  attr :name, :string, required: true
  attr :keys, :list, required: true
  attr :models, :list, required: true
  attr :selected_models, :list, required: true
  attr :selected_keys, :list, required: true
  attr :id_prefix, :string, required: true
  attr :bulk, :boolean, default: false
  attr :mint, :boolean, default: false, doc: "offer to create a key without leaving the form"
  attr :minted, :map, default: nil

  defp codex_policy_fields(assigns) do
    ~H"""
    <div class="space-y-3">
      <.input
        field={@form[:model_selection]}
        id={"#{@id_prefix}-model-selection"}
        type="select"
        label="Model access"
        options={[
          {"All available models", "all"},
          {"Selected models", "selected"}
        ]}
      />
      <fieldset>
        <div class="flex flex-wrap items-baseline justify-between gap-2">
          <legend class="text-sm font-medium">Selected model list</legend>
          <div :if={@bulk} class="flex gap-1">
            <button type="button" class="btn btn-ghost btn-xs" phx-click="codex_models_all">
              Select all
            </button>
            <button type="button" class="btn btn-ghost btn-xs" phx-click="codex_models_none">
              None
            </button>
          </div>
        </div>
        <Controls.picker
          id={"#{@id_prefix}-models"}
          name={"#{@name}[models]"}
          value={@selected_models}
          options={@models}
          placeholder={codex_model_placeholder(@form.params, @models)}
          aria-label="Models"
          multiple
        />
        <.input
          field={@form[:extra_models]}
          id={"#{@id_prefix}-extra-models"}
          label="Add model IDs not listed"
          placeholder="one-id, another-id"
        />
        <p class="text-xs text-base-content/65">
          All available models tracks discovery. Selected models uses this list. Key and quality
          restrictions apply.
        </p>
      </fieldset>

      <fieldset>
        <legend class="text-sm font-medium">Allowed keys</legend>
        <Controls.picker
          id={"#{@id_prefix}-keys"}
          name={"#{@name}[key_ids]"}
          value={@selected_keys}
          options={Enum.map(@keys, &{&1.name, &1.id, String.slice(&1.id, 0, 8)})}
          placeholder={if(@keys == [], do: "No active keys yet", else: "No keys chosen")}
          aria-label="Keys"
          multiple
        />
        <p class="text-xs text-base-content/65">
          Clients cannot use this account until you allow a key. You can edit the policy later.
        </p>
        <div :if={@mint} id={"#{@id_prefix}-new-key"} class="flex flex-wrap items-end gap-2">
          <div class="min-w-0 flex-1">
            <.input
              field={@form[:new_key_name]}
              id={"#{@id_prefix}-new-key-name"}
              label="Or create a key for this account"
              placeholder="codex-laptop"
              autocomplete="off"
            />
          </div>
          <div class="mb-2">
            <button
              type="button"
              id={"#{@id_prefix}-new-key-create"}
              phx-click="stage_codex_key"
              disabled={!is_nil(@minted)}
              class="btn btn-sm"
            >
              Stage key
            </button>
          </div>
        </div>
        <p :if={@mint} class="text-xs text-base-content/65">
          Review and save below to create the key before connecting the account.
        </p>
        <.codex_minted_key :if={@mint} minted={@minted} id_prefix={@id_prefix} />
      </fieldset>

      <details id={"#{@id_prefix}-credits"} class="rounded-lg border border-base-300 px-3 py-2">
        <summary class="cursor-pointer text-sm font-medium">Purchased Codex credits</summary>
        <div class="mt-2 space-y-2">
          <p class="text-xs text-base-content/65">
            Allow unbudgeted keys and selected models to spend this account's credits after included usage ends.
          </p>
          <Controls.picker
            id={"#{@id_prefix}-credit-keys"}
            name={"#{@name}[purchased_credit_key_ids]"}
            value={codex_selected(@form.params, "purchased_credit_key_ids")}
            options={Enum.map(@keys, &{&1.name, &1.id, String.slice(&1.id, 0, 8)})}
            placeholder="No keys authorized"
            aria-label="Keys authorized to use purchased credits"
            multiple
          />
          <.input
            field={@form[:purchased_credit_models]}
            id={"#{@id_prefix}-credit-models"}
            label="Model IDs authorized to use purchased credits"
            placeholder="one-id, another-id"
          />
        </div>
      </details>

      <details
        id={"#{@id_prefix}-economics"}
        class="rounded-lg border border-base-300 px-3 py-2"
      >
        <summary class="cursor-pointer text-sm font-medium">
          Declared economics (optional — defaults shown)
        </summary>
        <div class="mt-2 space-y-2">
          <p class="text-xs text-base-content/65">
            Your settings reserve quota for interactive work and estimate request costs for comparison.
          </p>
          <.input
            field={@form[:foreground_reserve_percent]}
            id={"#{@id_prefix}-foreground-reserve"}
            type="number"
            step="1"
            min="0"
            max="99"
            label="Foreground reserve (%) — batch traffic stops at this much quota used"
          />
          <.input
            field={@form[:scarcity_usd_per_request]}
            id={"#{@id_prefix}-scarcity"}
            type="number"
            step="any"
            min="0"
            label="Scarcity cost per request (USD) — opportunity cost as quota runs down"
          />
          <.input
            field={@form[:marginal_usd_per_request]}
            id={"#{@id_prefix}-marginal"}
            type="number"
            step="any"
            min="0"
            label="Marginal cost per request (USD) — blank for undeclared"
          />
          <.input
            field={@form[:subscription_usd_per_month]}
            id={"#{@id_prefix}-subscription-cost"}
            type="number"
            step="any"
            min="0"
            label="Subscription cost per month (USD) — blank for undeclared"
          />
        </div>
      </details>
    </div>
    """
  end

  defp codex_model_placeholder(%{"model_selection" => "all"}, []),
    do: "Discovered automatically after connecting"

  defp codex_model_placeholder(_params, []),
    do: "No model IDs known for this connection yet. Add them below."

  defp codex_model_placeholder(_params, _models), do: "No models chosen"
end
