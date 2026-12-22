defmodule IxwayWeb.UserLive.Passkeys do
  @moduledoc "Supports passkey sign-in and management of the current user's devices."

  use IxwayWeb, :live_view
  alias Ixway.Accounts.{AuthAttempts, Passkeys}

  alias WebauthnComponents.{
    AuthenticationComponent,
    AuthenticatorSelection,
    FindUser,
    PublicKeyCredentialCreationOptions,
    PublicKeyCredentialRequestOptions,
    RegistrationComponent,
    RelyingParty,
    User
  }

  @impl true
  def mount(params, session, socket) do
    scope = socket.assigns.current_scope
    managing = socket.assigns.live_action == :manage

    if Passkeys.available?() and
         (not managing or match?(%{user: %{identity_source: "local"}}, scope)) do
      {:ok,
       assign(socket,
         managing: managing,
         devices: if(managing, do: Passkeys.list(scope), else: []),
         browser: session["passkey_browser"],
         return_to: IxwayWeb.UserAuth.safe_return_to(params["return_to"]),
         auth_source: IxwayWeb.AuthSource.for_socket(socket),
         verification_keys: nil,
         approval: nil,
         public_key_options: nil,
         receipt: nil,
         page_title: if(managing, do: "Manage passkeys", else: "Sign in with a passkey")
       )}
    else
      {:ok,
       socket
       |> put_flash(:error, "Local passkeys are unavailable for this account.")
       |> redirect(to: ~p"/users/log-in")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={IxwayWeb.NavState.shell(@current_scope)}
      flash={@flash}
      current_scope={@current_scope}
    >
      <main class="ix-auth mx-auto space-y-4" id="local-passkeys">
        <.header>{@page_title}</.header>
        <%= if @managing do %>
          <p>
            Keep your existing sign-in method for recovery and device changes.
          </p>
          <p :if={@devices == []}>You have no registered passkeys.</p>
          <div :for={device <- @devices}>
            <strong>{device.name}</strong>
            <.form for={%{}} id={"remove-passkey-" <> device.id} phx-submit="remove">
              <input type="hidden" name="device" value={device.id} />
              <label :if={@current_scope.user.hashed_password}>
                Current password
                <input type="password" name="password" autocomplete="current-password" required />
              </label>
              <button class="btn btn-outline" type="submit">Remove passkey</button>
            </.form>
          </div>
          <.form
            :if={!@approval}
            for={%{}}
            id="prepare-passkey"
            phx-submit="prepare"
            class="space-y-3"
          >
            <label>Device name <input name="name" maxlength="64" required autocomplete="off" /></label>
            <label>
              Authenticator
              <select name="attachment"><option value="platform">This device</option><option value="key">
                Security key or phone
              </option></select>
            </label>
            <label :if={@current_scope.user.hashed_password}>
              Current password
              <input type="password" name="password" autocomplete="current-password" required />
            </label>
            <button type="submit" class="btn btn-primary">Add a passkey</button>
          </.form>
          <.live_component
            :if={@approval}
            id="register-passkey"
            module={RegistrationComponent}
            class="btn btn-primary"
            public_key_options={@public_key_options}
          >
            Register {@approval.name}
          </.live_component>
          <.link class="link" href={~p"/users/security"}>Back to account security</.link>
        <% else %>
          <.live_component
            id="authenticate-passkey"
            module={AuthenticationComponent}
            class="btn btn-primary"
            public_key_credential_request_options={
              %PublicKeyCredentialRequestOptions{user_verification: :required}
            }
          >
            Use a passkey
          </.live_component>
          <.form
            for={%{}}
            id="complete-passkey"
            action={~p"/users/log-in/passkey"}
            phx-trigger-action={!!@receipt}
          >
            <input :if={@return_to} type="hidden" name="return_to" value={@return_to} />
            <input type="hidden" name="receipt" value={@receipt} />
          </.form>
          <.link class="link" href={IxwayWeb.UserAuth.login_path(@return_to)}>
            Other sign-in methods
          </.link>
        <% end %>
      </main>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event(
        "prepare",
        %{"name" => name, "attachment" => attachment} = params,
        %{assigns: %{managing: true}} = socket
      ) do
    scope = socket.assigns.current_scope
    name = String.trim(name)

    with true <- byte_size(name) in 1..64 and attachment in ["platform", "key"],
         {:ok, session} <- Passkeys.authorize_change(scope, params["password"]) do
      options = %PublicKeyCredentialCreationOptions{
        rp: %RelyingParty{name: "Ixway", id: URI.parse(IxwayWeb.Endpoint.url()).host},
        user: %User{
          id: Ecto.UUID.dump!(scope.user.id),
          name: scope.user.email,
          display_name: scope.user.email
        },
        exclude_credentials:
          Enum.map(Passkeys.verification_keys(Ecto.UUID.dump!(scope.user.id)), fn k ->
            %WebauthnComponents.ExcludedCredential{id: k.id}
          end),
        authenticator_selection: %AuthenticatorSelection{
          resident_key: :required,
          user_verification: :required,
          authenticator_attachment:
            if(attachment == "key", do: :"cross-platform", else: :platform)
        }
      }

      approval = %{session: session, name: name, expires_at: System.monotonic_time(:second) + 60}
      {:noreply, assign(socket, public_key_options: options, approval: approval)}
    else
      _ -> reauthenticate(socket)
    end
  end

  def handle_event("remove", %{"device" => id} = params, %{assigns: %{managing: true}} = socket) do
    case Passkeys.remove(socket.assigns.current_scope, id, params["password"]) do
      {:ok, tokens} ->
        IxwayWeb.UserAuth.disconnect_sessions(Enum.map(tokens, &%{token: &1}))
        {:noreply, socket |> refresh_devices() |> put_flash(:info, "Passkey removed.")}

      _ ->
        reauthenticate(socket)
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        %Wax.AuthenticatorData{} = data,
        %{assigns: %{managing: true, approval: %{expires_at: expiry} = approval}} = socket
      ) do
    if expiry > System.monotonic_time(:second) and
         match?(
           {:ok, _},
           Passkeys.register(socket.assigns.current_scope, approval.session, approval.name, data)
         ) do
      {:noreply, socket |> refresh_devices() |> put_flash(:info, "Passkey registered.")}
    else
      reauthenticate(socket)
    end
  end

  def handle_info(
        %FindUser{user_handle: handle},
        %{assigns: %{managing: false, verification_keys: nil}} = socket
      ) do
    keys =
      if AuthAttempts.allow?(:source, {:passkey, socket.assigns.auth_source}),
        do: Passkeys.verification_keys(handle),
        else: []

    send_update(AuthenticationComponent, id: "authenticate-passkey", credentials: keys)
    {:noreply, assign(socket, :verification_keys, Map.new(keys, &{&1.id, &1}))}
  end

  def handle_info(%FindUser{}, socket), do: {:noreply, socket}

  def handle_info(
        {id, %Wax.AuthenticatorData{} = data},
        %{assigns: %{managing: false, verification_keys: keys}} = socket
      )
      when is_map(keys) do
    case Passkeys.exchange(keys[id], data, socket.assigns.browser) do
      {:ok, receipt} -> {:noreply, assign(socket, receipt: receipt, verification_keys: nil)}
      _ -> failed(socket)
    end
  end

  def handle_info(_, socket), do: failed(socket)

  defp failed(socket),
    do:
      {:noreply,
       socket
       |> assign(approval: nil, verification_keys: nil)
       |> put_flash(
         :error,
         "Passkey verification did not complete. Try again or use another sign-in method."
       )}

  defp reauthenticate(socket),
    do:
      {:noreply,
       socket
       |> assign(:approval, nil)
       |> put_flash(
         :error,
         "Sign in again with your existing account credentials before changing passkeys."
       )}

  defp refresh_devices(socket),
    do:
      assign(socket,
        devices: Passkeys.list(socket.assigns.current_scope),
        approval: nil,
        public_key_options: nil
      )
end
