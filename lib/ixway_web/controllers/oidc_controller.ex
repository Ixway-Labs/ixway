defmodule IxwayWeb.OIDCController do
  @moduledoc "Browser sign-in and confirmation of standalone organization identity enrollment."

  use IxwayWeb, :controller
  require Logger
  alias Ixway.Accounts.{AuthAttempts, IdentityPolicy, OIDC, StandaloneEnrollment}
  alias IxwayWeb.UserAuth

  plug :prepare when action in [:request, :enroll, :callback]
  plug :authenticate when action in [:request, :callback]

  @doc "Reports an authorization failure when the provider plug cannot redirect the browser."
  @spec request(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def request(conn, _params), do: provider_failure(conn, :authorization_request)

  @doc "Prepares the browser to continue enrollment through the step-up provider."
  @spec enroll(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def enroll(conn, _params), do: continue_signin(conn, ~p"/auth/oidc_step_up/continue")

  @doc "Resumes a live enrollment attempt bound to this browser session."
  @spec continue_enrollment(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def continue_enrollment(conn, %{"provider" => "oidc_step_up"}) do
    if StandaloneEnrollment.enabled?() and get_session(conn, :oidc_enrolling) == true and
         get_session(conn, :oidc_provider) == "oidc_step_up" and
         is_binary(get_session(conn, :oidc_attempt)) do
      conn |> put_resp_header("cache-control", "no-store") |> authenticate([])
    else
      refuse(conn, 401, diagnostic(:expired_attempt, "Sign-in expired. Please start again."))
    end
  end

  def continue_enrollment(conn, _params), do: refuse(conn, 404, "Sign-in connection unavailable.")

  # Browser CSP restricts form submissions to this origin, including redirects.
  # Finish the POST locally before a new top-level GET navigates to the issuer.
  defp continue_signin(conn, path) do
    conn |> put_resp_header("refresh", "0; url=" <> path) |> render(:continue_signin, path: path)
  end

  @doc "Checks the pending identity review before applying the user's decision."
  @spec confirm(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def confirm(conn, params) do
    attempt = get_session(conn, :oidc_candidate)
    conn = put_resp_header(conn, "cache-control", "no-store")

    if is_binary(attempt) and params["review"] == review_id(attempt) do
      decide(delete_session(conn, :oidc_candidate), attempt, params["decision"])
    else
      enrollment_failed(conn)
    end
  end

  defp decide(conn, attempt, "confirm") do
    case StandaloneEnrollment.confirm(attempt, conn.assigns.current_scope) do
      {:ok, _} ->
        conn
        |> put_flash(:info, "Organization sign-in connected. Sign in with your provider.")
        |> continue_signin(~p"/auth/oidc")

      _ ->
        enrollment_failed(conn)
    end
  end

  defp decide(conn, attempt, "cancel") do
    StandaloneEnrollment.discard(attempt, conn.assigns.current_scope)
    redirect(conn, to: ~p"/users/security")
  end

  defp decide(conn, _, _), do: enrollment_failed(conn)

  defp review_id(attempt), do: Base.url_encode64(:crypto.hash(:sha256, attempt), padding: false)

  @doc "Validates the provider result against the current sign-in attempt."
  @spec callback(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def callback(
        %{assigns: %{ueberauth_auth: auth, oidc_attempt: attempt, enrolling: true}} = conn,
        _params
      ) do
    case StandaloneEnrollment.stage(attempt, auth, conn.assigns.current_scope) do
      {:ok, identity} ->
        conn
        |> put_session(:oidc_candidate, attempt)
        |> render(:enrollment, identity: identity, review: review_id(attempt))

      _ ->
        enrollment_failed(conn)
    end
  end

  def callback(%{assigns: %{ueberauth_auth: auth, oidc_attempt: attempt}} = conn, _params) do
    case OIDC.finish_login(attempt, auth) do
      {:ok, user} ->
        OIDC.Provider.observed(:authenticated_callback)
        UserAuth.log_in_user(conn, user)

      {:error, :verification_required} when not is_nil(conn.assigns.current_scope) ->
        failed(
          conn,
          "Your identity provider did not return recent multi-factor verification. Please try again."
        )

      _ ->
        failed(conn)
    end
  end

  def callback(conn, _params), do: provider_failure(conn, :callback_verification)

  defp prepare(conn, _) do
    provider = conn.path_params["provider"]
    conn = put_resp_header(conn, "cache-control", "no-store")

    cond do
      not OIDC.enabled?() or not OIDC.provider?(provider) ->
        refuse(conn, 404, "Sign-in connection unavailable.")

      action_name(conn) == :enroll and
          (provider != "oidc_step_up" or not StandaloneEnrollment.enabled?()) ->
        refuse(conn, 404, "Sign-in connection unavailable.")

      action_name(conn) == :request ->
        prepare_sign_in(conn, provider)

      action_name(conn) == :enroll ->
        prepare_request(conn, provider, nil)

      true ->
        prepare_callback(conn, provider)
    end
  end

  defp authenticate(conn, _) do
    provider = if conn.path_params["provider"] == "oidc", do: :oidc, else: :oidc_step_up
    {strategy, options} = Application.fetch_env!(:ueberauth, Ueberauth)[:providers][provider]

    if action_name(conn) in [:request, :continue_enrollment] do
      purpose = if provider == :oidc, do: :sign_in, else: :step_up
      params = IdentityPolicy.authorization_params(purpose)
      # The strategy includes these server-owned values in its request object or PAR.
      conn = %{conn | params: params}
      options = Keyword.put(options, :authorization_params_passthrough, Map.keys(params))

      case Ueberauth.run_request(conn, provider, {strategy, options}) do
        %{halted: true, status: 302} = redirected ->
          OIDC.Provider.observed(:redirect)
          redirected

        unsuccessful ->
          provider_failure(unsuccessful, :authorization_request)
      end
    else
      Ueberauth.run_callback(conn, provider, {strategy, options})
    end
  end

  defp prepare_sign_in(conn, provider) do
    destination =
      UserAuth.safe_return_to(conn.params["return_to"]) ||
        UserAuth.safe_return_to(get_session(conn, :user_return_to))

    if provider == "oidc" and UserAuth.oidc_privileged_return_to?(destination) and
         OIDC.config()[:mfa_acrs] not in [nil, []] do
      conn
      |> redirect(to: ~p"/auth/oidc_step_up?#{%{return_to: destination}}")
      |> halt()
    else
      prepare_request(conn, provider, destination)
    end
  end

  defp prepare_request(conn, provider, destination) do
    source = IxwayWeb.AuthSource.from_conn(conn)

    with true <- AuthAttempts.allow?(:source, {:oidc, source}),
         :ok <- if(OIDC.provider_ready?(), do: :ok, else: {:error, :discovery}),
         {:ok, attempt} <-
           start_attempt(action_name(conn), provider, conn.assigns.current_scope, source) do
      conn
      |> delete_session(:oidc_candidate)
      |> put_session(:oidc_enrolling, action_name(conn) == :enroll)
      |> put_session(:oidc_attempt, attempt)
      |> put_session(:oidc_provider, provider)
      |> remember_destination(destination)
    else
      {:error, :discovery} ->
        provider_failure(conn, :discovery)

      {:error, :local_verification_required} ->
        conn
        |> put_flash(
          :error,
          diagnostic(
            :local_proof,
            "Verify your local password and required authenticator before connecting organization sign-in."
          )
        )
        |> redirect(to: UserAuth.login_path("/users/security"))
        |> halt()

      _ ->
        refuse(conn, 503, "Sign-in is temporarily unavailable. Please try again shortly.")
    end
  end

  defp start_attempt(:enroll, _provider, scope, source),
    do: StandaloneEnrollment.begin_login(scope, source)

  defp start_attempt(:request, provider, _scope, source), do: OIDC.begin_login(provider, source)

  defp prepare_callback(conn, provider) do
    token = get_session(conn, :oidc_attempt)
    matches = get_session(conn, :oidc_provider) == provider
    enrolling = get_session(conn, :oidc_enrolling) == true

    conn =
      conn
      |> delete_session(:oidc_attempt)
      |> delete_session(:oidc_provider)
      |> delete_session(:oidc_enrolling)

    if matches and OIDC.consume_login(token, provider) == :ok,
      do: conn |> assign(:oidc_attempt, token) |> assign(:enrolling, enrolling),
      else:
        refuse(conn, 401, diagnostic(:expired_attempt, "Sign-in expired. Please start again."))
  end

  defp remember_destination(conn, nil), do: conn
  defp remember_destination(conn, path), do: put_session(conn, :user_return_to, path)

  defp refuse(conn, status, message), do: conn |> put_status(status) |> text(message) |> halt()

  defp provider_failure(conn, :discovery) do
    refuse(
      conn,
      503,
      diagnostic(
        :discovery,
        "Provider discovery is unavailable. Contact your sign-in administrator."
      )
    )
  end

  defp provider_failure(conn, phase) do
    message =
      if phase == :authorization_request,
        do:
          "The provider sign-in request could not start. Ask your administrator to check the client registration and its authorization extensions.",
        else: "The provider response could not be verified. Start sign-in again."

    conn
    |> delete_session(:oidc_attempt)
    |> delete_session(:oidc_provider)
    |> delete_session(:oidc_enrolling)
    |> put_flash(:error, diagnostic(phase, message))
    |> redirect(to: UserAuth.login_path(get_session(conn, :user_return_to)))
    |> halt()
  end

  # Generate the correlation ID locally. Never inspect a strategy error, which
  # can contain provider response bodies, user-supplied parameters or claims.
  defp diagnostic(phase, message) do
    reference = Ecto.UUID.generate()
    Logger.warning("Organization sign-in failed phase=#{phase} reference=#{reference}")
    "#{message} Reference #{reference}."
  end

  defp enrollment_failed(conn) do
    conn
    |> put_flash(
      :error,
      diagnostic(
        :enrollment,
        "Verify your local sign-in and repeat provider MFA before confirming the identity."
      )
    )
    |> redirect(to: ~p"/users/security")
  end

  defp failed(
         conn,
         message \\ "Sign-in could not be completed. Your identity must be assigned to this installation."
       ) do
    {:ok, _} = Ixway.Access.audit(nil, :authentication_failed, nil, :denied, %{reason: "oidc"})

    conn
    |> put_flash(:error, diagnostic(:admission, message))
    |> redirect(to: UserAuth.login_path(get_session(conn, :user_return_to)))
  end
end
