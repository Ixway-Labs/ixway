defmodule IxwayWeb.UserLive.Security do
  @moduledoc "Personal TOTP enrollment and recent authentication assurance."
  use IxwayWeb, :html
  alias Ixway.Access
  alias Ixway.Accounts.{Assurance, StandaloneEnrollment}
  alias IxwayWeb.UserAuth

  attr :id, :string, required: true
  attr :scope, :map, required: true
  attr :return_to, :string, required: true
  attr :action_id, :string, default: nil
  attr :context, :atom, default: :settings, values: [:keys, :settings]

  @doc "Shows the verification step that can unlock a protected change."
  @spec change_notice(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def change_notice(assigns) do
    assigns =
      assign(assigns,
        enroll?: Assurance.needs_enrollment?(assigns.scope),
        external?: assigns.scope.user.identity_source == "external",
        needs_password?:
          assigns.scope.user.identity_source == "local" &&
            is_nil(assigns.scope.user.hashed_password) &&
            Assurance.recent?(assigns.scope.authenticated_at),
        optional?:
          !Access.development_owner?(assigns.scope) && is_nil(assigns.scope.user.totp_secret)
      )

    ~H"""
    <div
      id={@id}
      role="status"
      class="alert alert-error alert-soft flex flex-wrap items-center justify-between gap-3 text-sm"
    >
      <div class="min-w-0 flex-1">
        <p class="font-semibold">
          {cond do
            @external? -> "Verify multi-factor authentication with your provider"
            @enroll? -> "Set up an authenticator to make changes"
            @needs_password? -> "Set a password to make changes"
            true -> "Sign in again to make changes"
          end}
        </p>
        <%= cond do %>
          <% @enroll? -> %>
            <p>
              Your organization requires an authenticator for protected changes.
              <%= if is_nil(@scope.user.hashed_password) do %>
                Set a password first, then enroll your authenticator in Account settings.
              <% else %>
                Add one in Account settings.
              <% end %>
            </p>
          <% @needs_password? -> %>
            <p>
              Set a password in Account settings to continue.
              <span :if={@optional?}>Authenticator setup is optional.</span>
            </p>
          <% @external? -> %>
            <p>Verify your identity with your organization’s sign-in provider.</p>
          <% @context == :keys -> %>
            <p>
              You can review keys. Creating, rotating or revoking a key requires a recent sign-in.
            </p>
          <% true -> %>
            <p>
              You can review settings. Saving changes requires a recent password sign-in.
              <span :if={!is_nil(@scope.user.totp_secret)}>Enter your authenticator code at sign-in.</span>

              <span :if={@optional?}>Authenticator setup is optional.</span>
            </p>
        <% end %>
      </div>
      <div class="flex flex-wrap gap-2">
        <.link
          :if={@enroll? || @needs_password?}
          id={@action_id || "settings-account-security"}
          href={UserAuth.security_path(@return_to)}
          class="btn btn-sm"
        >
          {if @enroll?,
            do: "Set up authenticator in Account settings",
            else: "Set a password in Account settings"}
        </.link>
        <.link
          :if={!@enroll? && !@needs_password?}
          id={@action_id}
          href={IxwayWeb.AccessPolicy.authentication_path(@scope, @return_to)}
          class="btn btn-sm"
        >
          {if @external?, do: "Verify with identity provider", else: "Sign in again"}
        </.link>
        <.link
          :if={!@enroll? && !@needs_password? && !@external? && @optional? && @context == :settings}
          id="settings-account-security"
          href={UserAuth.security_path(@return_to)}
          class="btn btn-ghost btn-sm"
        >
          Account security
        </.link>
      </div>
    </div>
    """
  end

  attr :current_scope, :any, required: true
  attr :enrollment, :map, default: nil
  attr :connected, :boolean, default: false
  attr :return_to, :string, default: nil

  attr :recent_authentication, :boolean, required: true

  @spec section(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def section(assigns) do
    assigns =
      assign(assigns,
        development_owner: Access.development_owner?(assigns.current_scope),
        needs_enrollment: Assurance.needs_enrollment?(assigns.current_scope)
      )

    ~H"""
    <.panel id="account-security" title="Account security" subtitle="Sign-in methods">
      <:actions :if={
        @current_scope.user.identity_source == "local" and !Ixway.ManagedPolicy.managed?()
      }>
        <.link class="btn btn-sm btn-outline" href={~p"/users/security/passkeys"}>Manage passkeys</.link>
      </:actions>
      <div class="space-y-4 p-4 text-sm">
        <.form
          :if={@current_scope.user.identity_source == "local" && StandaloneEnrollment.enabled?()}
          for={%{}}
          action={~p"/auth/oidc_step_up/enroll"}
          method="post"
          id="connect-organization-signin"
          class="space-y-2"
        >
          <p>
            Verify your local password and any required authenticator within ten minutes of connecting.
          </p>
          <button type="submit" class="btn btn-outline btn-sm">Verify organization identity</button>
          <.info label="How connecting organization sign-in works">
            Verify with fresh provider MFA, then review the identity.
            Confirm to replace local sign-in, or cancel to keep your local account.
          </.info>
        </.form>
        <.assurance_notice
          :if={@current_scope.user.identity_source == "local"}
          development_owner={@development_owner}
          needs_enrollment={@needs_enrollment}
          has_authenticator={!is_nil(@current_scope.user.totp_secret)}
          has_password={!is_nil(@current_scope.user.hashed_password)}
          show_sign_in={
            !@recent_authentication ||
              (@return_to != nil && @current_scope.user.hashed_password != nil &&
                 !Access.assured?(@current_scope) &&
                 (!@needs_enrollment || @current_scope.authenticated_method != "password"))
          }
          return_to={@return_to}
        />
        <p
          :if={@current_scope.user.identity_source == "external"}
          id="external-account-security"
          class="ix-notice"
        >
          Your identity provider manages multi-factor authentication.
          <.link
            href={~p"/auth/oidc_step_up?#{%{return_to: @return_to || "/users/settings"}}"}
            class="link"
          >Verify with your identity provider</.link>
        </p>
        <.form
          :if={!@enrollment && @current_scope.user.identity_source == "local"}
          for={to_form(%{}, as: "enroll")}
          id="begin-totp-form"
          method="post"
          phx-submit="begin"
          class="space-y-3"
        >
          <.input
            :if={@current_scope.user.hashed_password}
            id="begin-totp-current-password"
            name="enroll[current_password]"
            value=""
            type="password"
            label="Current password"
            autocomplete="current-password"
            required
          />
          <.button id="begin-totp" disabled={!@connected} class="btn btn-outline btn-sm">{if @current_scope.user.totp_secret,
            do: "Replace authenticator",
            else: "Set up authenticator"}</.button>
        </.form>
        <div :if={@enrollment} id="totp-enrollment" class="space-y-4">
          <div :if={@enrollment.qr} class="space-y-2">
            <p>Scan this QR code with your authenticator, then enter its six-digit code below.</p>
            <img
              id="totp-qr"
              src={@enrollment.qr}
              alt="QR code to add this Ixway account to your authenticator"
              width="256"
              height="256"
              class="h-auto max-w-full rounded-box"
            />
          </div>
          <a href={@enrollment.uri} class="link">Open in an authenticator on this device</a>
          <details id="totp-manual" open={is_nil(@enrollment.qr)}>
            <summary class="cursor-pointer">Enter a setup key manually</summary>
            <code class="mt-2 block select-all break-all">{@enrollment.secret}</code>
          </details>
          <.form
            for={to_form(%{}, as: "user")}
            id="totp-confirm"
            method="post"
            action={~p"/users/verify-mfa"}
          >
            <input type="hidden" name="user[action]" value="confirm_enrollment" />
            <input :if={@return_to} type="hidden" name="user[return_to]" value={@return_to} />
            <.input
              name="user[totp_code]"
              value=""
              type="text"
              label="Authenticator code"
              autocomplete="one-time-code"
              inputmode="numeric"
              required
            />
            <.button>Confirm enrollment</.button>
          </.form>
        </div>
        <.form
          :if={@current_scope.user.totp_secret && !@enrollment}
          for={to_form(%{}, as: "user")}
          id="totp-verify"
          method="post"
          action={~p"/users/verify-mfa"}
        >
          <input :if={@return_to} type="hidden" name="user[return_to]" value={@return_to} />
          <.input
            name="user[totp_code]"
            value=""
            type="text"
            label="Authenticator code"
            autocomplete="one-time-code"
            inputmode="numeric"
            required
          />
          <.button>Verify authenticator</.button>
        </.form>
        <p :if={@current_scope.user.totp_secret} class="text-xs text-muted">
          Verify your current authenticator before replacing it. If you have lost access, contact your deployment operator.
        </p>
      </div>
    </.panel>
    """
  end

  attr :needs_enrollment, :boolean, default: false
  attr :development_owner, :boolean, required: true
  attr :has_authenticator, :boolean, required: true
  attr :return_to, :string, default: nil
  attr :has_password, :boolean, default: true

  attr :show_sign_in, :boolean, default: true

  @doc "Explains the current enrollment policy without deciding authorization."
  @spec assurance_notice(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def assurance_notice(assigns) do
    assigns =
      assign(assigns, :login_path, UserAuth.login_path(assigns.return_to || ~p"/users/settings"))

    ~H"""
    <p :if={@needs_enrollment} id="authenticator-required-assurance">
      Your organization requires an authenticator for protected changes.
      <span :if={@return_to && !@show_sign_in && @has_password}>Your recent sign-in is confirmed. Finish authenticator setup to return to the protected page.</span>
      <span :if={@return_to && !@show_sign_in && !@has_password}>
        Your email sign-in is confirmed.
        <a href="#account-password-panel" class="link">Set a password</a> to continue.
      </span>
    </p>
    <div
      :if={!@needs_enrollment && @development_owner && !@has_authenticator}
      id="development-owner-assurance"
    >
      <p>
        Authenticator enrollment is optional for the owner of this development instance.
        Administration and content exports require a password or email-link sign-in.
      </p>
      <p class="mt-2">
        Once you enroll an authenticator, it is required at sign-in. Privileged actions then
        require a recent password sign-in and authenticator verification.
      </p>
      <.link navigate={~p"/configure/access"} class="link mt-2 inline-block">Manage access</.link>
    </div>
    <div
      :if={!@needs_enrollment && !@development_owner && !@has_authenticator}
      id="authenticator-optional-assurance"
    >
      <p>
        Authenticator enrollment is optional. Administration and content exports require
        a password sign-in.
      </p>
      <p class="mt-2">
        Once you enroll an authenticator, it is required at sign-in. Protected changes then
        require a recent password sign-in and authenticator verification.
      </p>
      <p :if={!@has_password} id="password-setup-required" class="mt-2">
        <a href="#account-password-panel" class="link">Set a password</a> to make protected changes.
      </p>
    </div>
    <div :if={@has_authenticator} id="privileged-assurance">
      <p>
        Administration and content exports require a password sign-in and authenticator verification.
      </p>
      <p :if={!@has_password} id="password-setup-required" class="mt-2">
        <a href="#account-password-panel" class="link">Set a password</a> to make protected changes.
      </p>
    </div>
    <p :if={@show_sign_in} class="flex flex-wrap gap-4">
      <.link href={@login_path} class="link">Sign in again</.link>
    </p>
    """
  end
end
