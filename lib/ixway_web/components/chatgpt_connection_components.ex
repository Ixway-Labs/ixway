defmodule IxwayWeb.ChatGPTConnectionComponents do
  @moduledoc "Guided ChatGPT device authorization and separate connection/usage health."
  use IxwayWeb, :html
  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  attr :login, :map, default: nil
  attr :account, :map, default: nil
  attr :can_manage, :boolean, required: true
  attr :id_prefix, :string, default: "codex"

  @spec device_login(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def device_login(assigns) do
    assigns = assign(assigns, :status, if(assigns.login, do: assigns.login.status, else: :idle))

    ~H"""
    <div id={"#{@id_prefix}-device-login"} class="space-y-3 rounded-box border border-base-300 p-4">
      <div>
        <h3 class="font-semibold">
          {if @account, do: "Reconnect #{@account.label}", else: "Connect ChatGPT"}
        </h3>
        <p class="mt-1 text-sm text-muted">
          Sign in with ChatGPT. ixway collects the login and renews it automatically.
        </p>
      </div>
      <p :if={@account} id={"#{@id_prefix}-reconnect-summary"} class="text-sm text-muted">
        Use the same ChatGPT account. Its routes, allowed keys, models and account policy stay in place.
        <code class="mt-1 block break-all font-mono text-xs">{@account.provider_account_id}</code>
      </p>
      <p
        :if={@status == :failed}
        id={"#{@id_prefix}-device-error"}
        role="alert"
        class="text-sm text-error"
      >
        {login_error(@login.error)}
      </p>
      <div
        :if={@status in [:starting, :verifying]}
        role="status"
        class="flex items-center gap-2 text-sm"
      >
        <span class="ix-spinner" aria-hidden="true"></span>
        {if @status == :starting, do: "Preparing ChatGPT sign-in…", else: "Verifying this login…"}
      </div>
      <div :if={@status == :waiting} id={"#{@id_prefix}-device-code"} class="space-y-3">
        <p class="text-sm">Open ChatGPT, sign in, and enter this one-time code.</p>
        <.copy_block
          id={"#{@id_prefix}-one-time-code"}
          value={@login.code}
          label="One-time sign-in code"
        />
        <a
          href={@login.verification_url}
          target="_blank"
          rel="noopener noreferrer"
          class="btn btn-primary btn-sm"
        >
          Open ChatGPT
        </a>
        <p class="text-xs text-muted">
          Waiting for authorization. This attempt expires after 10 minutes.
        </p>
      </div>
      <p :if={@status == :review} role="status" class="text-sm">
        {if @account,
          do: "ChatGPT sign-in received. Review this login, then save it below.",
          else:
            "ChatGPT sign-in received. Choose the allowed models and keys below, then connect the account."}
      </p>
      <p :if={@status == :saved} role="status" class="text-sm">
        ChatGPT sign-in saved. ixway is checking this connection’s usage.
      </p>
      <p :if={@status == :connected} role="status" class="text-sm">ChatGPT is connected.</p>
      <p :if={@status == :paused} role="status" class="text-sm">
        ChatGPT sign-in saved. This account remains paused.
      </p>
      <div class="flex flex-wrap gap-2">
        <button
          :if={@status in [:idle, :failed]}
          id={"#{@id_prefix}-device-start"}
          type="button"
          phx-click="start_codex_login"
          disabled={!@can_manage}
          aria-describedby={if !@can_manage, do: "settings-reauthenticate"}
          class="btn btn-primary btn-sm"
        >
          {if @account, do: "Sign in to ChatGPT", else: "Connect ChatGPT"}
        </button>
        <button
          :if={@status in [:starting, :waiting, :verifying, :review]}
          id={"#{@id_prefix}-device-cancel"}
          type="button"
          phx-click="cancel_codex_login"
          class="btn btn-ghost btn-sm"
        >Cancel sign-in</button>
        <.link
          :if={@account}
          id={"#{@id_prefix}-reconnect-cancel"}
          patch={IxwayWeb.Configure.path("gateway") <> "#managed-subscriptions"}
          class="btn btn-ghost btn-sm"
        >Done / connect another account</.link>
      </div>
      <p :if={@status in [:idle, :failed]} class="text-xs text-muted">
        By connecting, you authorize ixway to use this account and manage this login’s renewal.
        Only the keys and models you allow can use it.
      </p>
    </div>
    """
  end

  defp login_error(:login_unavailable),
    do:
      "ChatGPT sign-in is unavailable on this gateway. Configure the Codex sign-in helper, or use advanced file import below."

  defp login_error(:login_expired), do: "This sign-in attempt expired. Start a new one."

  defp login_error(:login_busy),
    do: "This gateway has several sign-ins in progress. Try again shortly."

  defp login_error(:login_declined),
    do:
      "ChatGPT sign-in did not complete. Check that device-code sign-in is enabled in ChatGPT security settings, then try again."

  defp login_error(:helper_stop_refused),
    do:
      "The helper refused its shutdown request. Ask your operator to check the packaged sign-in helper."

  defp login_error(:helper_exit_timeout),
    do:
      "The helper did not confirm exit within five seconds. Ask your operator to run the packaged Codex smoke check."

  defp login_error(_), do: "The sign-in result could not be verified. Start a new attempt."

  attr :account, :map, required: true

  @spec account_health(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def account_health(assigns) do
    ~H"""
    <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-sm">
      <dt class="text-muted">Connection</dt>
      <dd>{connection_health(@account)}</dd>
      <dt class="text-muted">Usage</dt>
      <dd>{usage_health(@account)}</dd>
    </dl>
    """
  end

  defp connection_health(%{state: "revoked"}), do: "Removed from ixway"
  defp connection_health(%{state: "reauth_required"}), do: "Sign-in needed"

  defp connection_health(%{last_sync_error: %{"recovery" => "configuration"}}),
    do: "Provider configuration needs attention"

  defp connection_health(%{last_sync_error: %{"operation" => "refresh"}}),
    do: "Renewal delayed · retrying automatically"

  defp connection_health(_), do: "Login stored · renewal automatic"

  defp usage_health(%{state: "active"}), do: "Last usage check passed"

  defp usage_health(%{state: state}) when state in ["revoked", "reauth_required"],
    do: "Unavailable until sign-in"

  defp usage_health(%{state: "paused"}), do: "Account paused"

  defp usage_health(%{last_sync_error: error}) when map_size(error) > 0,
    do: "Check delayed · retrying automatically"

  defp usage_health(_), do: "Waiting for the first check"
end
