defmodule IxwayWeb.UserLive.Login do
  @moduledoc "Handles password sign-in, magic-link requests and reauthentication prompts."

  use IxwayWeb, :live_view

  require Logger

  alias Ixway.Accounts
  alias Ixway.Accounts.{Assurance, IdentityPolicy, OIDC}
  alias Ixway.Management.Navigation
  alias IxwayWeb.UserAuth

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        oidc_enabled: OIDC.enabled?() and assigns.live_action != :recovery,
        registration_url: Navigation.registration_url(),
        external_account:
          Ixway.ManagedPolicy.managed?() or
            match?(%{user: %{identity_source: "external"}}, assigns.current_scope),
        privileged_return:
          UserAuth.privileged_return_to?(assigns.return_to) or
            match?("/users/security?return_to=" <> _, assigns.return_to) or
            (match?("/configure/organization?codex_account=" <> _, assigns.return_to) or
               match?("/configure/providers?codex_account=" <> _, assigns.return_to) or
               match?("/configure/backends?codex_account=" <> _, assigns.return_to)),
        security_path:
          if(match?("/users/security?return_to=" <> _, assigns.return_to),
            do: assigns.return_to,
            else: UserAuth.security_path(assigns.return_to)
          ),
        needs_enrollment: Assurance.needs_enrollment?(assigns.current_scope),
        development_owner: Ixway.Access.development_owner?(assigns.current_scope),
        has_authenticator:
          match?(%{user: %{totp_secret: secret}} when not is_nil(secret), assigns.current_scope)
      )

    assigns = assign(assigns, :password_required?, password_required?(assigns))

    ~H"""
    <Layouts.app
      shell={IxwayWeb.NavState.shell(@current_scope)}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
    >
      <div class="ix-auth mx-auto">
        <div class="text-center">
          <.header>
            <p>Log in</p>
            <:subtitle>
              <%= cond do %>
                <% @live_action == :recovery -> %>
                  Use your recovery password and authenticator.
                <% @company_only -> %>
                  Sign in through your company identity provider.
                <% @registration_url && !@current_scope && !@privileged_return -> %>
                  Need an account or have an invite code?
                  <.link
                    href={@registration_url}
                    class="font-semibold text-primary-text hover:underline"
                  >
                    Register for an Ixway account now!
                  </.link>
                <% @external_account -> %>
                  Via your identity provider
                <% @privileged_return -> %>
                  Recent sign-in needed
                <% @current_scope -> %>
                  Recent sign-in needed
                <% true -> %>
                  Have an invitation? <.link
                    navigate={~p"/users/register"}
                    class="font-semibold text-primary-text hover:underline"
                    phx-no-format
                  >Accept it</.link>.
              <% end %>
            </:subtitle>
          </.header>
          <.disclosure
            :if={@current_scope || (!@company_only && (@external_account || @privileged_return))}
            id="reauth-why"
            summary="Why sign in again?"
            class="mt-1 text-left"
          >
            <%= cond do %>
              <% @external_account -> %>
                Protected changes require recent multi-factor verification.
              <% @privileged_return -> %>
                <.privileged_reauthentication_notice
                  development_owner={@development_owner}
                  needs_enrollment={@needs_enrollment}
                  has_authenticator={@has_authenticator}
                />
                <span :if={@current_scope}>You can keep browsing without signing in again.</span>
                <span
                  :if={!@development_owner && !@company_only}
                  id="email-assurance-note"
                  class="block"
                >
                  Email sign-in lets you browse and set a password.
                </span>
              <% @current_scope && @return_to == "/users/settings" -> %>
                <span id="reauth-explanation">
                  Sign in with your password or email link to return to your account settings.
                </span>
              <% true -> %>
                <span id="reauth-explanation">
                  Some changes need a recent login.

                  You can keep browsing without signing in again.
                </span>
            <% end %>
          </.disclosure>
          <.link
            :if={@current_scope}
            id="reauth-return"
            navigate={authenticated_return(@return_to, @current_scope)}
            class="mt-3 inline-block text-sm underline"
          >
            {return_label(@return_to)}
          </.link>
          <.link
            :if={@privileged_return && !@external_account && !@company_only}
            id="reauth-security"
            navigate={@security_path}
            class="mt-3 block text-sm underline"
          >
            Account security: set up an authenticator or password
          </.link>
        </div>

        <div :if={@oidc_enabled} class="ix-auth-card" id="oidc-sign-in">
          <.link
            id="oidc-login"
            href={oidc_path("oidc", @return_to)}
            class="btn btn-primary"
          >
            Sign in with your identity provider
          </.link>
          <.link
            :if={!@company_only && (@privileged_return || @external_account)}
            id="oidc-step-up"
            href={oidc_path("oidc_step_up", @return_to)}
            class="btn btn-outline"
          >
            Verify for protected changes
          </.link>
        </div>

        <p :if={@offer_linking_help} class="text-sm">
          Already use a local account? Sign in locally, then open Account security to connect your organization identity.
        </p>

        <div :if={local_mail_adapter?() && !@external_account && !@company_only} class="ix-notice">
          <p>
            Local mail adapter. Sent emails: <.link href="/dev/mailbox" class="underline">mailbox</.link>.
          </p>
        </div>

        <div
          :if={operator_mailbox_adapter?() && !@external_account && !@company_only}
          class="ix-notice"
          id="operator-mailbox-notice"
        >
          <p>
            This instance keeps sign-in links in a private mailbox. Ask the operator for your link.
          </p>
          <details class="mt-2">
            <summary class="cursor-pointer underline">I operate this instance</summary>
            <p class="mt-2">
              In your Compose directory, create the first owner using your email address.
            </p>
            <pre class="mt-2 overflow-x-auto whitespace-pre-wrap break-all"><code>docker compose exec ixway /opt/ixway/bin/ixway rpc 'Ixway.Release.bootstrap_owner("<var class="not-italic">you@example.com</var>")'</code></pre>
            <p class="mt-2">
              Choose Send magic link, then read the private mailbox within five minutes.
            </p>
            <pre class="mt-2 overflow-x-auto whitespace-pre-wrap break-all"><code>docker compose exec ixway /opt/ixway/bin/ixway rpc 'Ixway.Release.take_local_mail("<var class="not-italic">you@example.com</var>") |&gt; IO.inspect()'</code></pre>
            <p>Open the returned link privately. Reading the message removes it.</p>
          </details>
        </div>

        <.link
          :if={!@external_account && !@company_only && !@current_scope && !@privileged_return}
          class="btn btn-outline"
          href={passkey_path(@return_to)}
        >
          Sign in with a passkey
        </.link>

        <div
          :if={!@external_account && (!@company_only || @live_action == :recovery || @current_scope)}
          class="ix-auth-card"
        >
          <.form
            :let={f}
            :if={!@password_required? && !@company_only}
            for={@form}
            id="login_form_magic"
            action={~p"/users/log-in"}
            phx-submit="submit_magic"
          >
            <input
              :if={@return_to}
              id="login_form_magic_return_to"
              type="hidden"
              name="user[return_to]"
              value={@return_to}
            />
            <.input
              field={f[:email]}
              type="email"
              label="Email"
              autocomplete="username"
              spellcheck="false"
              required
              phx-mounted={JS.focus()}
            />
            <.button class="btn btn-primary w-full">
              Send magic link
            </.button>
          </.form>

          <p :if={@company_only} id="recovery-owner-signin" class="mb-3 text-sm">
            The recovery owner can sign in here with their password and authenticator.
          </p>
          <p :if={@password_required? && !@company_only} class="mb-3 text-sm">
            Use your password to unlock this change.<span :if={@has_authenticator}> You will also need your authenticator code.</span>
          </p>
          <div :if={!@password_required? && !@company_only} class="ix-divider">or</div>

          <.form
            :let={f}
            for={@form}
            id="login_form_password"
            action={~p"/users/log-in"}
            phx-submit="submit_password"
            phx-trigger-action={@trigger_submit}
          >
            <input
              :if={@return_to}
              id="login_form_password_return_to"
              type="hidden"
              name="user[return_to]"
              value={@return_to}
            />
            <.input
              field={f[:email]}
              type="email"
              label="Email"
              autocomplete="username"
              spellcheck="false"
              required
            />
            <.input
              field={@form[:password]}
              type="password"
              label="Password"
              autocomplete="current-password"
              spellcheck="false"
            />
            <.button class="btn btn-primary w-full" name={@form[:remember_me].name} value="true">
              Log in and stay logged in <span aria-hidden="true">→</span>
            </.button>
            <.button class="btn btn-primary btn-soft w-full mt-2">
              Log in only this time
            </.button>
          </.form>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp password_required?(
         %{privileged_return: true, current_scope: %{user: %{hashed_password: password}}} =
           assigns
       ) do
    is_binary(password) and (assigns.needs_enrollment or !assigns.development_owner)
  end

  defp password_required?(_assigns), do: false

  attr :needs_enrollment, :boolean, default: false
  attr :development_owner, :boolean, required: true
  attr :has_authenticator, :boolean, default: false

  @doc "Explains privileged login requirements using the current compiled assurance policy."
  @spec privileged_reauthentication_notice(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def privileged_reauthentication_notice(assigns) do
    ~H"""
    <span id="reauth-explanation">
      <%= cond do %>
        <% @needs_enrollment -> %>
          Verify your password, then set up an authenticator to return to this page.
        <% @development_owner -> %>
          Changes on this development instance need a recent password or email-link sign-in.
        <% @has_authenticator -> %>
          These changes need a password sign-in and authenticator verification.
        <% true -> %>
          These changes need a recent password sign-in.

          Authenticator setup is optional.
      <% end %>
    </span>
    """
  end

  @impl true
  def mount(params, session, socket) do
    email =
      Phoenix.Flash.get(socket.assigns.flash, :email) ||
        get_in(socket.assigns, [:current_scope, Access.key(:user), Access.key(:email)])

    form = to_form(%{"email" => email}, as: "user")

    {company_only, linking_help} =
      login_options(socket.assigns.live_action, socket.assigns.current_scope)

    {:ok,
     assign(socket,
       page_title: "Log in",
       company_only: company_only,
       offer_linking_help: linking_help,
       form: form,
       trigger_submit: false,
       return_to:
         IxwayWeb.BrowserSession.login_path(params["resume"]) ||
           UserAuth.safe_return_to(params["return_to"]) ||
           UserAuth.safe_return_to(session["user_return_to"]),
       auth_source: IxwayWeb.AuthSource.for_socket(socket),
       device: IxwayWeb.DeviceCookie.from_session(session)
     )}
  end

  defp login_options(:recovery, _scope), do: {true, false}

  defp login_options(_action, scope) do
    enforced = not is_nil(IdentityPolicy.recovery_owner_id())
    anonymous = is_nil(scope)
    company_only = enforced or (anonymous and IdentityPolicy.provider_only_login?())
    {company_only, anonymous and not company_only and Accounts.StandaloneEnrollment.enabled?()}
  end

  @impl true
  def handle_event("submit_password", _params, socket) do
    {:noreply, assign(socket, :trigger_submit, true)}
  end

  def handle_event("submit_magic", %{"user" => %{"email" => email}}, socket) do
    email = if is_binary(email) and byte_size(email) <= 160, do: email, else: ""
    allowed = Accounts.AuthAttempts.allow?(:source, {:login_mail, socket.assigns.auth_source})
    user = if allowed, do: Accounts.get_user_by_email(email)

    if user do
      # Failure is logged for the operator but the flash below stays generic:
      # a mailer error only happens for addresses that have an account, so a
      # different message here would confirm account existence to a stranger.
      case Accounts.deliver_login_instructions(
             user,
             &magic_link_url(&1, socket.assigns.return_to),
             source: socket.assigns.auth_source,
             device: socket.assigns.device
           ) do
        {:ok, _email} -> :ok
        {:error, _reason} -> Logger.error("could not send a login email")
      end
    end

    info =
      if operator_mailbox_adapter?(),
        do:
          "If your email is in our system, your operator can retrieve a sign-in link from the private mailbox.",
        else:
          "If your email is in our system, you will receive instructions for logging in shortly."

    {:noreply,
     socket
     |> put_flash(:info, info)
     |> push_navigate(to: UserAuth.login_path(socket.assigns.return_to))}
  end

  def handle_event("submit_magic", _params, socket),
    do: handle_event("submit_magic", %{"user" => %{"email" => ""}}, socket)

  defp magic_link_url(token, nil), do: url(~p"/users/log-in/#{token}")

  defp magic_link_url(token, return_to),
    do: url(~p"/users/log-in/#{token}?#{%{return_to: return_to}}")

  defp oidc_path(provider, nil), do: ~p"/auth/#{provider}"

  defp oidc_path(provider, return_to),
    do: ~p"/auth/#{provider}?#{%{return_to: return_to}}"

  defp passkey_path("/users/log-in?resume=" <> _ = return_to),
    do: ~p"/users/log-in/passkey?#{%{return_to: return_to}}"

  defp passkey_path(_return_to), do: ~p"/users/log-in/passkey"

  defp authenticated_return("/users/log-in?resume=" <> _, scope),
    do: IxwayWeb.AccessPolicy.landing_path(scope)

  defp authenticated_return(return_to, scope),
    do: return_to || IxwayWeb.AccessPolicy.landing_path(scope)

  defp return_label("/users/settings"), do: "Return to account settings"
  defp return_label("/settings" <> _), do: "Return to settings"
  defp return_label("/access"), do: "Return to access management"
  defp return_label("/connect"), do: "Return to connections"

  defp return_label("/configure/providers?codex_account=" <> _),
    do: "Continue reconnecting ChatGPT"

  defp return_label("/configure/backends?codex_account=" <> _),
    do: "Continue reconnecting ChatGPT"

  defp return_label("/configure/organization?codex_account=" <> _),
    do: "Return to ChatGPT reconnect"

  defp return_label("/configure/access"), do: "Return to access management"
  defp return_label("/configure/routing" <> _), do: "Return to routing"
  defp return_label("/configure/" <> _), do: "Return to settings"

  defp return_label(path) when path in ["/fleet/traffic", "/gateway"],
    do: "Return to Gateway overview"

  defp return_label("/fleet"), do: "Return to providers and models"
  defp return_label("/routing"), do: "Return to routing decisions"
  defp return_label("/me/keys/connect"), do: "Return to connections"
  defp return_label("/users/security"), do: "Return to account security"
  defp return_label(_destination), do: "Return to overview"

  # Two mail banners, one per non-delivering adapter. Local is dev's: mail goes
  # to the in-memory mailbox preview. The operator mailbox is the default (see
  # config/runtime.exs): mail goes to the private operator mailbox — and that banner is the
  # difference between "the login email never came" being a dead end and being
  # a pointer at where the link actually is.
  defp local_mail_adapter? do
    Application.get_env(:ixway, Ixway.Mailer)[:adapter] == Swoosh.Adapters.Local
  end

  defp operator_mailbox_adapter? do
    Application.get_env(:ixway, Ixway.Mailer)[:adapter] == Ixway.Mailer.OperatorMailbox
  end
end
