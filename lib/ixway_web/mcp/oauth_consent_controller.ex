defmodule IxwayWeb.MCP.OAuthConsentController do
  @moduledoc "Browser authorization and session-bound scope decisions for control MCP clients."

  use IxwayWeb, :controller

  alias Ixway.Accounts.{AuthAttempts, Scope}
  alias Ixway.MCP
  alias Ixway.MCP.{OAuthClients, Tokens}
  alias Ixway.Operator.Settings
  alias IxwayWeb.{AccessPolicy, UserAuth}
  alias IxwayWeb.MCP.{OAuth, OAuthConsentHTML, OAuthTokenController}

  @cookie "__Secure-ixway-mcp-oauth"
  @salt "control MCP browser authorization v1"
  @attempt_seconds 600
  @continue_seconds 120
  @consent_path "/users/mcp/consent"
  @continue_path "/users/mcp/continue"
  @cookie_options [path: "/users/mcp", same_site: "Lax", http_only: true, secure: true]

  plug :protect_response

  @doc "Validates the client request and starts a browser authorization attempt."
  @spec authorize(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def authorize(conn, params) do
    policy_revision = Settings.control_mcp_oauth_revision()

    with issuer when is_binary(issuer) <- OAuth.issuer(),
         %{"client_id" => client_id, "redirect_uri" => redirect} <- params,
         true <- OAuthClients.known?(client_id, redirect),
         true <- AuthAttempts.allow?(:mcp_oauth_authorize, conn.assigns.auth_source),
         {:ok, name} <- OAuthClients.verify(client_id, redirect) do
      authorize_request(conn, params, issuer, name, policy_revision)
    else
      nil -> send_resp(conn, 404, "")
      _ -> failure(conn, "Ixway could not verify this connector and its return address.")
    end
  end

  defp authorize_request(conn, params, issuer, name, policy_revision) do
    request = %{
      id: Ecto.UUID.generate(),
      state: state(params["state"]),
      issuer: issuer,
      resource: OAuth.resource(issuer),
      policy_revision: policy_revision,
      client_id: params["client_id"],
      redirect_uri: params["redirect_uri"],
      name: name,
      user_id: holder_id(conn.assigns.current_scope),
      started_at: System.system_time(:second)
    }

    with {:ok, challenge} <- validate_request(params, request),
         {:ok, scopes} <- requested_scopes(params["scope"]) do
      conn
      |> put_attempt(
        {:request, Map.merge(request, %{challenge: challenge, scopes: scopes})},
        @attempt_seconds
      )
      |> redirect(to: @consent_path)
    else
      {:error, error} -> redirect(conn, external: callback(request, error: error))
    end
  end

  defp validate_request(params, request) do
    cond do
      params["response_type"] != "code" ->
        {:error, "unsupported_response_type"}

      params["resource"] != request.resource ->
        {:error, "invalid_target"}

      Map.get(params, "response_mode", "query") != "query" or
          (Map.has_key?(params, "state") and is_nil(request.state)) ->
        {:error, "invalid_request"}

      true ->
        validate_challenge(params["code_challenge_method"], params["code_challenge"])
    end
  end

  defp validate_challenge("S256", challenge)
       when is_binary(challenge) and byte_size(challenge) == 43 do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, challenge),
      do: {:ok, challenge},
      else: {:error, "invalid_request"}
  end

  defp validate_challenge(_method, _challenge), do: {:error, "invalid_request"}

  defp requested_scopes(nil), do: {:ok, ["self:read"]}

  defp requested_scopes(value) when is_binary(value) and byte_size(value) <= 100 do
    names = value |> String.split(" ", trim: true) |> Enum.uniq()

    if names != [] and Enum.all?(names, &match?({:ok, _}, MCP.parse_scope(&1))),
      do: {:ok, names},
      else: {:error, "invalid_scope"}
  end

  defp requested_scopes(_value), do: {:error, "invalid_scope"}

  @doc "Shows the pending client's requested permissions to the current user."
  @spec consent(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def consent(conn, _params) do
    scope = conn.assigns.current_scope

    case request(conn) do
      {:ok, attempt} -> begin_consent(conn, scope, attempt)
      _ -> expired(conn)
    end
  end

  defp begin_consent(conn, nil, _attempt) do
    redirect(conn, to: UserAuth.login_path(@consent_path))
  end

  defp begin_consent(conn, scope, %{user_id: nil} = attempt) do
    attempt = %{attempt | user_id: scope.actor_id}
    conn |> put_attempt({:request, attempt}, @attempt_seconds) |> render_consent(scope, attempt)
  end

  defp begin_consent(conn, %Scope{actor_id: id} = scope, %{user_id: id} = attempt),
    do: render_consent(conn, scope, attempt)

  defp begin_consent(conn, _scope, _attempt), do: expired(conn)

  defp render_consent(conn, scope, attempt) do
    render(conn, :consent,
      attempt: attempt,
      email: scope.user.email,
      ineligible: Tokens.ineligible_scopes(scope),
      can_issue: Tokens.can_issue?(scope),
      auth_path: AccessPolicy.authentication_path(scope, @consent_path),
      error: conn.assigns[:consent_error]
    )
  end

  @doc "Checks the bound session and records approval or refusal of the requested scopes."
  @spec decide(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def decide(conn, params) do
    with %Scope{actor_id: user_id, auth_session_id: session} = scope when is_binary(session) <-
           conn.assigns.current_scope,
         {:ok, %{user_id: ^user_id, id: id} = attempt} <- request(conn),
         true <- params["attempt"] == id do
      decide(conn, params, scope, attempt)
    else
      _ -> expired(conn)
    end
  end

  defp decide(conn, %{"decision" => "deny"}, _scope, attempt),
    do: complete(conn, attempt, error: "access_denied")

  defp decide(conn, %{"decision" => "allow", "scopes" => scopes}, scope, attempt) do
    if Tokens.can_issue?(scope) and allowed_scopes?(scopes, scope, attempt) do
      authorization =
        attempt
        |> Map.take([
          :id,
          :client_id,
          :redirect_uri,
          :resource,
          :challenge,
          :name,
          :user_id,
          :policy_revision
        ])
        |> Map.merge(%{scopes: Enum.uniq(scopes), session_id: scope.auth_session_id})

      complete(conn, attempt, code: OAuthTokenController.code(conn, authorization))
    else
      consent_error(conn, scope, attempt)
    end
  end

  defp decide(conn, _params, scope, attempt), do: consent_error(conn, scope, attempt)

  defp allowed_scopes?(scopes, scope, attempt) when is_list(scopes) and scopes != [] do
    eligible = Tokens.ineligible_scopes(scope)

    Enum.all?(scopes, fn name ->
      with true <- name in attempt.scopes,
           {:ok, parsed} <- MCP.parse_scope(name) do
        not Map.has_key?(eligible, parsed)
      else
        _ -> false
      end
    end)
  end

  defp allowed_scopes?(_scopes, _scope, _attempt), do: false

  defp consent_error(conn, scope, attempt) do
    conn
    |> put_status(400)
    |> assign(
      :consent_error,
      "Select at least one permission you can grant and verify your sign-in."
    )
    |> render_consent(scope, attempt)
  end

  # Finish the CSRF-protected form locally. The next top-level GET can leave
  # Ixway without tripping the browser's same-origin form-action policy.
  defp complete(conn, attempt, params) do
    conn
    |> put_attempt(
      {:complete, attempt.user_id, attempt.issuer, attempt.policy_revision,
       callback(attempt, params)},
      @continue_seconds
    )
    |> put_resp_header("refresh", "0; url=" <> @continue_path)
    |> render(:continue, path: @continue_path)
  end

  @doc "Returns the completed authorization decision to the validated client destination."
  @spec continue(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def continue(conn, _params) do
    with {:ok, {:complete, user_id, issuer, policy_revision, url}} <-
           get_attempt(conn, @continue_seconds),
         true <- policy_revision == Settings.control_mcp_oauth_revision(),
         ^user_id <- holder_id(conn.assigns.current_scope),
         ^issuer <- OAuth.issuer() do
      conn |> clear_attempt() |> redirect(external: url)
    else
      _ -> expired(conn)
    end
  end

  defp callback(attempt, params) do
    params = Keyword.put(params, :iss, attempt.issuer)
    params = if attempt.state, do: Keyword.put(params, :state, attempt.state), else: params
    attempt.redirect_uri <> "?" <> URI.encode_query(params)
  end

  defp state(value) when is_binary(value) and byte_size(value) in 1..512 do
    if Regex.match?(~r/\A[\x20-\x7E]+\z/, value), do: value
  end

  defp state(_value), do: nil

  defp holder_id(%Scope{actor_id: id}), do: id
  defp holder_id(_scope), do: nil

  defp request(conn) do
    with {:ok, {:request, %{policy_revision: policy_revision} = attempt}} <-
           get_attempt(conn, @attempt_seconds),
         true <- policy_revision == Settings.control_mcp_oauth_revision(),
         true <- attempt.issuer == OAuth.issuer(),
         true <- System.system_time(:second) - attempt.started_at < @attempt_seconds do
      {:ok, attempt}
    end
  end

  defp get_attempt(conn, max_age) do
    case fetch_cookies(conn).req_cookies[@cookie] do
      value when is_binary(value) and byte_size(value) <= 4_096 ->
        Plug.Crypto.decrypt(conn.secret_key_base, @salt, value, max_age: max_age)

      _ ->
        :error
    end
  end

  defp put_attempt(conn, data, max_age) do
    encrypted = Plug.Crypto.encrypt(conn.secret_key_base, @salt, data, max_age: max_age)
    put_resp_cookie(conn, @cookie, encrypted, [max_age: max_age] ++ @cookie_options)
  end

  defp clear_attempt(conn), do: delete_resp_cookie(conn, @cookie, @cookie_options)

  defp expired(conn),
    do:
      conn
      |> clear_attempt()
      |> failure(
        "This request expired or belongs to another sign-in. Start again from your connector."
      )

  defp failure(conn, message), do: conn |> put_status(400) |> render(:failure, message: message)

  defp protect_response(conn, _opts) do
    conn
    |> put_view(html: OAuthConsentHTML)
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
  end
end
