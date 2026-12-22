defmodule IxwayWeb.UserSessionController do
  @moduledoc "Browser session creation, credential changes, second-factor checks and sign-out."

  use IxwayWeb, :controller

  alias Ixway.{Access, Accounts}
  alias Ixway.Accounts.{AuthAttempts, MFA, Passkeys}
  alias IxwayWeb.UserAuth

  plug :limit_source
       when action in [:create, :passkey, :complete_mfa, :verify_mfa, :update_password]

  @doc "Consumes a passkey receipt bound to this browser and completes sign-in."
  @spec passkey(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def passkey(conn, params) do
    result =
      Passkeys.consume(
        get_session(conn, :passkey_browser),
        params["receipt"],
        fn user ->
          conn
          |> delete_session(:passkey_browser)
          |> delete_session(:login_mfa)
          |> store_return_to(params)
          |> complete_login(user, %{}, "Welcome back!", "passkey")
        end
      )

    case result do
      {:ok, conn} ->
        conn

      _ ->
        conn
        |> put_flash(:error, "Passkey sign-in expired. Try again.")
        |> redirect(to: UserAuth.login_path(params["return_to"]))
    end
  end

  @doc "Handles password and magic-link sign-in, including invitation decisions."
  @spec create(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create(conn, %{"_action" => "confirmed"} = params) do
    conn
    |> delete_session(:login_mfa)
    |> store_return_to(params)
    |> create(params, "User confirmed successfully.")
  end

  def create(conn, params) do
    conn
    |> delete_session(:login_mfa)
    |> store_return_to(params)
    |> create(params, "Welcome back!")
  end

  defp store_return_to(conn, params) do
    user_params = if is_map(params["user"]), do: params["user"], else: %{}

    case UserAuth.safe_return_to(params["return_to"]) ||
           UserAuth.safe_return_to(user_params["return_to"]) do
      nil -> conn
      path -> put_session(conn, :user_return_to, path)
    end
  end

  # magic link login
  defp create(conn, %{"user" => %{"token" => token} = user_params}, info) do
    decision = if user_params["invitation_decision"] == "accept", do: :accept, else: :sign_in

    case Accounts.login_user_by_magic_link(token, decision) do
      {:ok, {user, tokens_to_disconnect}} ->
        UserAuth.disconnect_sessions(tokens_to_disconnect)

        complete_login(conn, user, user_params, info, "magic_link")

      {:error, reason} when reason in [:invitation_required, :invalid_invitation, :forbidden] ->
        authentication_failure("admission")

        conn
        |> put_flash(
          :error,
          "Your email link is valid, but this account still needs admission. " <>
            "Open your current invitation or contact your instance administrator."
        )
        |> redirect(to: ~p"/users/log-in")

      {:error, :credential_recovery_required} ->
        authentication_failure("recovery_required")

        conn
        |> put_flash(
          :error,
          "This account has an unverified password and cannot sign in with an email link. " <>
            "Contact your instance administrator for credential recovery."
        )
        |> redirect(to: ~p"/users/log-in")

      _ ->
        conn
        |> put_flash(:error, "The link is invalid or it has expired.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  # email + password login
  defp create(conn, %{"user" => user_params}, info) when is_map(user_params) do
    email =
      case Map.get(user_params, "email") do
        email when is_binary(email) -> email
        _ -> ""
      end

    password = Map.get(user_params, "password", "")

    device = IxwayWeb.DeviceCookie.claim(conn)

    if user = Accounts.get_user_by_email_and_password(email, password, device: device) do
      complete_login(conn, user, user_params, info, "password")
    else
      # In order to prevent user enumeration attacks, don't disclose whether the email is registered.
      authentication_failure("credentials")

      conn
      |> put_flash(:error, "Invalid email or password")
      |> put_flash(:email, String.slice(email, 0, 160))
      |> redirect(to: ~p"/users/log-in")
    end
  end

  defp create(conn, _params, _info) do
    conn |> put_flash(:error, "Invalid email or password") |> redirect(to: ~p"/users/log-in")
  end

  @doc "Changes the current account password and handles the resulting session revocation."
  @spec update_password(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def update_password(conn, %{"user" => user_params} = params) when is_map(user_params) do
    user = conn.assigns.current_scope.user

    result =
      Ixway.Commands.run_committed(
        conn.assigns.current_scope,
        &Accounts.sudo_mode?(&1.user),
        fn -> Accounts.update_user_password(user, user_params) end,
        fn -> {:error, :reauthenticate} end,
        %{action: :password_change, resource: user.id}
      )

    case result do
      {:ok, {:ok, {updated_user, expired_tokens}}} ->
        UserAuth.disconnect_sessions(expired_tokens)
        password_updated(conn, updated_user, params)

      {status, {:error, %Ecto.Changeset{}}} when status in [:ok, :error] ->
        password_validation_failed(conn)

      _ ->
        conn
        |> put_session(:user_return_to, ~p"/users/settings")
        |> put_flash(:error, "Sign in again before updating your password.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  def update_password(conn, _params), do: password_validation_failed(conn)

  defp password_updated(conn, %{totp_secret: secret}, params) when not is_nil(secret) do
    # Changing a password revoked every prior session and proof. The settings
    # form supplies no new second factor, so finish successfully and require a
    # fresh login instead of attempting authentication after the committed edit.
    conn
    |> put_flash(
      :info,
      "Password updated successfully. Sign in with your new password and authenticator code."
    )
    |> UserAuth.log_out_user(UserAuth.login_path(password_return_to(params)))
  end

  defp password_updated(conn, user, params) do
    params = put_in(params, ["user", "email"], user.email)

    conn
    |> put_session(:user_return_to, password_return_to(params) || ~p"/users/settings")
    |> create(params, "Password updated successfully!")
  end

  defp password_return_to(params),
    do: UserAuth.safe_return_to(get_in(params, ["user", "return_to"]))

  defp password_validation_failed(conn) do
    conn
    |> put_flash(:error, "Password could not be updated. Check its length and confirmation.")
    |> redirect(to: ~p"/users/settings")
  end

  @doc "Ends the browser's authenticated session."
  @spec delete(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def delete(conn, _params) do
    conn
    |> put_flash(:info, "Logged out successfully.")
    |> UserAuth.log_out_user()
  end

  @doc "Verifies a second factor for an authenticated account action."
  @spec verify_mfa(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def verify_mfa(conn, %{"user" => params}) when is_map(params) do
    scope = Access.current(conn.assigns.current_scope)
    destination = UserAuth.safe_return_to(params["return_to"])

    result =
      case {scope, params["action"]} do
        {%{user: _user}, "confirm_enrollment"} ->
          MFA.confirm_enrollment(scope, params["totp_code"])

        {%{user: user}, _} ->
          MFA.authenticate(user, params["totp_code"])

        _ ->
          {:error, :forbidden}
      end

    case result do
      {:ok, user} ->
        conn
        |> put_session(:user_return_to, mfa_return_to(user, destination))
        |> UserAuth.log_in_user(user, %{})

      _ ->
        authentication_failure("mfa")

        conn
        |> put_flash(:error, "Verification failed. Sign in again or retry a new code.")
        |> redirect(to: UserAuth.security_path(destination))
    end
  end

  def verify_mfa(conn, _params) do
    conn
    |> put_flash(:error, "Verification failed. Sign in again or retry a new code.")
    |> redirect(to: ~p"/users/security")
  end

  defp mfa_return_to(_user, nil), do: ~p"/users/security"

  defp mfa_return_to(user, destination) do
    if user.authenticated_method == "password" and Accounts.sudo_mode?(user),
      do: destination,
      else: UserAuth.login_path(destination)
  end

  defp complete_login(conn, user, params, info, method) do
    user = %{
      user
      | authenticated_at: DateTime.utc_now(:second),
        authenticated_method: method,
        mfa_proof: nil,
        auth_session_id: nil,
        mfa_verified_at: nil
    }

    if user.identity_source == "local" && user.totp_secret && is_nil(params["totp_code"]) do
      case MFA.begin_login(user) do
        {:ok, token} ->
          conn
          |> put_session(:login_mfa, %{
            "user_id" => user.id,
            "token" => token,
            "remember_me" => params["remember_me"] == "true"
          })
          |> redirect(to: ~p"/users/log-in/authenticator")

        {:error, _} ->
          conn
          |> put_flash(:error, "Sign-in could not be completed.")
          |> redirect(to: ~p"/users/log-in")
      end
    else
      finish_primary(conn, user, params, info)
    end
  end

  defp finish_primary(conn, user, params, info) do
    result =
      if is_nil(user.totp_secret),
        do: {:ok, user},
        else: MFA.authenticate(user, Map.get(params, "totp_code"))

    case result do
      {:ok, user} ->
        conn |> put_flash(:info, info) |> UserAuth.log_in_user(user, params)

      _ ->
        authentication_failure("mfa")

        conn
        |> put_flash(:error, "A valid authenticator code is required.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  @doc "Checks the authenticator code for a pending sign-in before granting a session."
  @spec complete_mfa(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def complete_mfa(conn, %{"user" => %{"totp_code" => code}}) when is_binary(code) do
    with %{"user_id" => id, "token" => token, "remember_me" => remember?} <-
           get_session(conn, :login_mfa),
         {:ok, user} <- MFA.finish_login(id, token, code) do
      conn
      |> delete_session(:login_mfa)
      |> put_flash(:info, "Welcome back!")
      |> UserAuth.log_in_user(user, %{"remember_me" => to_string(remember?)})
    else
      {:error, :invalid_code} ->
        authentication_failure("mfa")

        conn
        |> put_flash(:error, "Enter a valid authenticator code.")
        |> redirect(to: ~p"/users/log-in/authenticator")

      _ ->
        conn
        |> delete_session(:login_mfa)
        |> put_flash(:error, "Sign in again to request a new verification.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  def complete_mfa(conn, _params), do: redirect(conn, to: ~p"/users/log-in/authenticator")

  defp limit_source(conn, _opts) do
    if AuthAttempts.allow?(:source, IxwayWeb.AuthSource.from_conn(conn)) do
      conn
    else
      destination = if action_name(conn) == :passkey, do: conn.params["return_to"]

      conn
      |> put_flash(:error, "Sign-in could not be completed. Please try again later.")
      |> redirect(to: UserAuth.login_path(destination))
      |> halt()
    end
  end

  defp authentication_failure(reason) do
    {:ok, _} = Access.audit(nil, :authentication_failed, nil, :denied, %{reason: reason})
    :ok
  end
end
