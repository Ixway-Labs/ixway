defmodule IxwayWeb.UserLive.Settings do
  @moduledoc "Manages personal account details, data export and usage preferences."

  use IxwayWeb, :live_view

  alias Ixway.Accounts
  alias Ixway.Accounts.{DataExport, MFA}
  alias IxwayWeb.UserAuth

  @impl true
  def render(assigns) do
    assigns = assign_new(assigns, :form_connected, fn -> false end)

    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:account_settings}
    >
      <div id="account-settings" class="mx-auto max-w-3xl space-y-6">
        <.page_heading title="Account settings" scope={@current_email}>
          <:info label="About account settings">
            Manage your email, password, authenticator and account preferences.
          </:info>
        </.page_heading>

        <div
          :if={!@recent_authentication && !(@current_scope.user.identity_source == "external")}
          id="account-settings-reauthenticate"
          role="status"
          class="rounded-box border border-info/30 bg-info/5 p-4"
        >
          <p class="text-sm font-medium">Sign in again to make account changes</p>
          <p class="mt-1 text-sm text-base-content/70">
            Use your password or an email sign-in link to change your credentials.
          </p>
          <.link
            id="account-settings-sign-in"
            href={UserAuth.login_path(UserAuth.account_settings_path(@return_to))}
            class="btn btn-primary btn-sm mt-3"
          >
            Sign in again
          </.link>
        </div>

        <IxwayWeb.Extensions.slot slot={:account_settings} current_scope={@current_scope} />

        <p
          :if={@current_scope.user.identity_source == "external"}
          id="external-account-settings"
          class="ix-notice"
        >
          Your identity provider manages your sign-in credentials. Contact your organization administrator to change your identity or contact address.
        </p>
        <div
          :if={!(@current_scope.user.identity_source == "external")}
          class="grid gap-6 md:grid-cols-2"
        >
          <.panel
            id="account-email-panel"
            title="Email address"
            subtitle="For sign-in and account messages"
          >
            <.form
              for={@email_form}
              id="email_form"
              method="post"
              phx-submit="update_email"
              phx-change="validate_email"
              class="space-y-4 p-4"
            >
              <.input
                field={@email_form[:email]}
                type="email"
                label="Email"
                autocomplete="username"
                spellcheck="false"
                required
              />
              <.input
                :if={!is_nil(@current_scope.user.hashed_password)}
                field={@email_form[:current_password]}
                id="email_form_current_password"
                type="password"
                label="Current password"
                autocomplete="current-password"
                value=""
                required
              />
              <p class="text-xs text-base-content/65">
                Confirm the change using the link sent to your new address.
              </p>
              <.button
                id="email-submit"
                variant="primary"
                phx-disable-with="Changing..."
                disabled={!@form_connected || !@recent_authentication}
              >Change Email</.button>
            </.form>
          </.panel>

          <.panel
            id="account-password-panel"
            title="Password"
            subtitle="At least 12 characters"
          >
            <.form
              for={@password_form}
              id="password_form"
              action={~p"/users/update-password"}
              method="post"
              phx-change="validate_password"
              phx-submit="update_password"
              phx-trigger-action={
                @trigger_submit and @recent_authentication and
                  Accounts.recent_authentication?(@current_scope.user)
              }
              class="space-y-4 p-4"
            >
              <input
                :if={@return_to}
                type="hidden"
                name="user[return_to]"
                value={@return_to}
              />
              <input
                name={@password_form[:email].name}
                type="hidden"
                id="hidden_user_email"
                spellcheck="false"
                value={@current_email}
              />
              <.input
                :if={!is_nil(@current_scope.user.hashed_password)}
                field={@password_form[:current_password]}
                id="password_form_current_password"
                type="password"
                label="Current password"
                autocomplete="current-password"
                value=""
                required
              />
              <.input
                field={@password_form[:password]}
                type="password"
                label="New password"
                autocomplete="new-password"
                spellcheck="false"
                required
              />
              <.input
                field={@password_form[:password_confirmation]}
                type="password"
                label="Confirm new password"
                autocomplete="new-password"
                spellcheck="false"
              />
              <.button
                id="password-submit"
                variant="primary"
                phx-disable-with="Saving..."
                disabled={!@recent_authentication}
              >Save Password</.button>
            </.form>
          </.panel>
        </div>
        <IxwayWeb.UserLive.Security.section
          current_scope={@current_scope}
          enrollment={@enrollment}
          connected={@form_connected}
          recent_authentication={@recent_authentication}
          return_to={@return_to}
        />
        <.panel
          id="account-data"
          title="Your account data"
          subtitle="Personal records on this installation"
        >
          <div class="space-y-3 p-4">
            <p class="text-sm">
              Download your profile, preferences, identity bindings, access grants, credential metadata and security events.
            </p>
            <.link href={Ixway.Docs.url("data-and-privacy#account-export")} class="link">
              What the export covers
            </.link>
            <div :if={!@account_export}>
              <button
                type="button"
                id="prepare-account-export"
                class="btn btn-outline btn-sm"
                phx-click="prepare_account_export"
                phx-disable-with="Preparing…"
              >
                Prepare or resume export
              </button>
            </div>
            <.form
              :if={@account_export}
              for={%{}}
              method="get"
              action={~p"/users/settings/account-data/#{@account_export.id}"}
              id="download-account-export"
            >
              <p class="text-sm">
                This snapshot has {@account_export.pages} {if @account_export.pages == 1,
                  do: "page",
                  else: "pages"} and is available until {DateTime.to_iso8601(
                  @account_export.expires_at
                )}.
              </p>
              <label>Page
              <input
                name="page"
                type="number"
                min="1"
                max={@account_export.pages}
                value="1"
                required
                class="input input-sm w-24"
              /></label>
              <button class="btn btn-primary btn-sm" type="submit">Download JSON</button>
            </.form>
          </div>
        </.panel>
        <.panel
          id="usage-preference"
          title="Platform usage measurement"
          subtitle="Your account preference"
        >
          <.form
            for={to_form(%{"opt_out" => @current_scope.user.usage_analytics_opt_out}, as: :usage)}
            id="usage-preference-form"
            phx-submit="usage_preference"
            class="space-y-3 p-4"
          >
            <.input
              type="checkbox"
              name="usage[opt_out]"
              value="true"
              checked={@confirm_exclusion || @current_scope.user.usage_analytics_opt_out}
              label="Exclude my activity from optional usage measurements"
            />
            <p class="text-xs text-muted">
              Applies to future local analytics and maintainer telemetry. Already aggregated counts cannot be attributed to your account. Security audit recording continues.
            </p>
            <.button id="usage-preference-save" type="submit" class="btn btn-outline btn-sm">Save preference</.button>
          </.form>
        </.panel>
        <.editor_surface
          :if={@confirm_exclusion}
          id="usage-exclusion-dialog"
          title="Exclude your activity?"
          narrow
          cancel={JS.push("usage_preference", value: %{decision: "cancel"})}
        >
          <p class="text-sm">
            Daily usage totals protect your privacy by excluding account identifiers, prompts and queries.
            <.link
              href={Ixway.Docs.url("data-and-privacy#usage-examples")}
              target="_blank"
              rel="noopener noreferrer"
              class="link"
            >
              View sample measurements and privacy details (opens in a new tab).
            </.link>
          </p>
          <p class="mt-3 text-sm">
            Exclude your future activity from both local analytics and maintainer telemetry?
          </p>
          <button
            id="confirm-usage-exclusion"
            type="button"
            class="btn btn-primary btn-sm mt-4"
            phx-click="usage_preference"
            phx-value-decision="confirm"
          >Exclude my activity</button>
        </.editor_surface>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def mount(%{"token" => token}, _session, socket) do
    user = socket.assigns.current_scope.user

    socket =
      if Accounts.recent_authentication?(user) do
        confirm_email(socket, user, token)
      else
        put_flash(
          socket,
          :error,
          "Sign in again, then reopen your email-change link to confirm it."
        )
      end

    {:ok, push_navigate(socket, to: ~p"/users/settings")}
  end

  def mount(params, _session, socket) do
    user = socket.assigns.current_scope.user
    email_changeset = Accounts.change_user_email(user, %{}, validate_unique: false)
    password_changeset = Accounts.change_user_password(user, %{}, hash_password: false)

    socket =
      socket
      |> assign(:page_title, "Account settings")
      |> assign(:form_connected, connected?(socket))
      |> assign(:recent_authentication, Accounts.recent_authentication?(user))
      |> assign(:current_email, user.email)
      |> assign(:email_form, to_form(email_changeset))
      |> assign(:password_form, to_form(password_changeset))
      |> assign(:account_export, nil)
      |> assign(:enrollment, nil)
      |> assign(:confirm_exclusion, false)
      |> assign(:trigger_submit, false)
      |> assign(:return_to, UserAuth.safe_return_to(params["return_to"]))

    if connected?(socket), do: Process.send_after(self(), :account_settings_refresh, 15_000)

    {:ok, socket}
  end

  @impl true
  def handle_event("prepare_account_export", _, socket) do
    case DataExport.prepare(socket.assigns.current_scope) do
      {:ok, snapshot} ->
        {:noreply, assign(socket, :account_export, snapshot)}

      {:error, :read_only} ->
        {:noreply,
         put_flash(socket, :error, "This read-only installation cannot prepare an export.")}

      {:error, :forbidden} ->
        path =
          IxwayWeb.AccessPolicy.authentication_path(
            socket.assigns.current_scope,
            "/users/settings"
          )

        {:noreply,
         socket
         |> put_flash(:error, "Verify your sign-in to prepare your account data.")
         |> redirect(to: path)}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, "Your account export could not be prepared. Try again.")}
    end
  end

  def handle_event("begin", params, socket) do
    password = get_in(params, ["enroll", "current_password"])

    case MFA.begin_enrollment(socket.assigns.current_scope, password) do
      {:ok, enrollment} ->
        qr = enrollment_qr(enrollment.uri)
        {:noreply, assign(socket, :enrollment, Map.put(enrollment, :qr, qr))}

      {:error, :current_password} ->
        {:noreply, put_flash(socket, :error, "That is not your current password.")}

      {:error, :encryption_key_unavailable} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Authenticator setup is unavailable. Contact your deployment operator."
         )}

      _ ->
        message =
          if is_nil(socket.assigns.current_scope.user.totp_secret),
            do: "Sign in again before setting up your authenticator.",
            else: "Sign in again and verify your existing authenticator before replacing it."

        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("usage_preference", %{"usage" => %{"opt_out" => "true"}}, socket),
    do: {:noreply, assign(socket, :confirm_exclusion, true)}

  def handle_event("usage_preference", %{"usage" => %{"opt_out" => "false"}}, socket),
    do: save_usage_preference(socket, false)

  def handle_event(
        "usage_preference",
        %{"decision" => "confirm"},
        %{assigns: %{confirm_exclusion: true}} = socket
      ),
      do: save_usage_preference(socket, true)

  def handle_event("usage_preference", _, socket),
    do: {:noreply, assign(socket, :confirm_exclusion, false)}

  def handle_event("validate_email", %{"user" => user_params}, socket) when is_map(user_params) do
    email_form =
      socket.assigns.current_scope.user
      |> Accounts.change_user_email(user_params, validate_unique: false)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, email_form: email_form)}
  end

  def handle_event("update_email", %{"user" => user_params}, socket) when is_map(user_params) do
    user = socket.assigns.current_scope.user

    if Accounts.recent_authentication?(user) do
      case Accounts.change_user_email(user, user_params) do
        %{valid?: true} = changeset ->
          result =
            Accounts.deliver_user_update_email_instructions(
              Ecto.Changeset.apply_changes(changeset),
              user.email,
              &url(~p"/users/settings/confirm-email/#{&1}"),
              source:
                Map.get(socket.assigns, :auth_source) || IxwayWeb.AuthSource.for_socket(socket),
              current_password: user_params["current_password"]
            )

          email_delivery_result(socket, result, changeset)

        changeset ->
          {:noreply, assign(socket, :email_form, to_form(changeset, action: :insert))}
      end
    else
      reauthenticate(socket)
    end
  end

  def handle_event("validate_password", %{"user" => user_params}, socket)
      when is_map(user_params) do
    password_form =
      socket.assigns.current_scope.user
      |> Accounts.change_user_password(user_params, hash_password: false)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, password_form: password_form)}
  end

  def handle_event("update_password", %{"user" => user_params}, socket)
      when is_map(user_params) do
    user = socket.assigns.current_scope.user

    if Accounts.recent_authentication?(user) do
      case Accounts.change_user_password(user, user_params, hash_password: false) do
        %{valid?: true} = changeset ->
          {:noreply, assign(socket, trigger_submit: true, password_form: to_form(changeset))}

        changeset ->
          {:noreply, assign(socket, password_form: to_form(changeset, action: :insert))}
      end
    else
      reauthenticate(socket)
    end
  end

  def handle_event(event, _params, socket)
      when event in ["update_email", "update_password", "validate_email", "validate_password"],
      do: {:noreply, put_flash(socket, :error, "The account change could not be submitted.")}

  @impl true
  def handle_info(:account_settings_refresh, socket) do
    Process.send_after(self(), :account_settings_refresh, 15_000)

    {:noreply,
     assign(
       socket,
       :recent_authentication,
       Accounts.recent_authentication?(socket.assigns.current_scope.user)
     )}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp enrollment_qr(uri) do
    case QQR.encode(uri, mode: :byte) do
      {:ok, matrix} ->
        "data:image/svg+xml;base64," <> Base.encode64(QQR.BitMatrix.to_svg(matrix))

      {:error, _too_large} ->
        nil
    end
  end

  defp save_usage_preference(socket, opt_out) do
    case Ixway.PlatformAnalytics.set_opt_out(socket.assigns.current_scope, opt_out) do
      {:ok, _user} ->
        {:noreply,
         socket
         |> assign(:confirm_exclusion, false)
         |> assign(:current_scope, Ixway.Access.current(socket.assigns.current_scope))
         |> put_flash(:info, "Usage measurement preference saved.")}

      _ ->
        {:noreply,
         put_flash(socket, :error, "Your preference could not be saved. Reload and retry.")}
    end
  end

  defp confirm_email(socket, user, token) do
    case Accounts.update_user_email(user, token) do
      {:ok, _user} ->
        put_flash(socket, :info, "Email changed successfully.")

      {:error, _} ->
        put_flash(socket, :error, "Email change link is invalid or it has expired.")
    end
  end

  defp email_delivery_result(socket, {:error, :current_password}, changeset) do
    form =
      changeset
      |> Ecto.Changeset.add_error(:current_password, "is not valid")
      |> Map.put(:action, :insert)
      |> to_form()

    {:noreply, assign(socket, :email_form, form)}
  end

  defp email_delivery_result(socket, result, _changeset),
    do: email_delivery_result(socket, result)

  defp email_delivery_result(socket, {:ok, _}) do
    info =
      case Application.get_env(:ixway, Ixway.Mailer)[:adapter] do
        Ixway.Mailer.OperatorMailbox ->
          "Ask the operator for the email change link from the private mailbox."

        Swoosh.Adapters.Local ->
          "This instance keeps email in a local mailbox instead of sending it — " <>
            "the link confirming your email change is at /dev/mailbox."

        _delivering ->
          "A link to confirm your email change has been sent to the new address."
      end

    {:noreply, socket |> clear_flash(:error) |> put_flash(:info, info)}
  end

  defp email_delivery_result(socket, {:error, :reauthenticate}), do: reauthenticate(socket)

  defp email_delivery_result(socket, {:error, %Ecto.Changeset{} = changeset}),
    do: {:noreply, assign(socket, :email_form, to_form(changeset, action: :insert))}

  defp email_delivery_result(socket, {:error, :delivery_failed}) do
    {:noreply,
     socket
     |> clear_flash(:info)
     |> put_flash(:error, "The email-change link could not be sent. Please retry shortly.")}
  end

  defp email_delivery_result(socket, _) do
    {:noreply,
     socket
     |> clear_flash(:info)
     |> put_flash(:error, "Email-change delivery is temporarily unavailable. Please retry later.")}
  end

  defp reauthenticate(socket) do
    {:noreply,
     socket
     |> assign(:trigger_submit, false)
     |> clear_flash(:info)
     |> put_flash(
       :error,
       "Use your password or an email sign-in link to save account changes."
     )}
  end
end
