defmodule IxwayWeb.MCP.OAuthTokenController do
  @moduledoc "OAuth discovery and token exchange for the control MCP resource."

  use IxwayWeb, :controller

  alias Ixway.Access
  alias Ixway.Accounts.AuthAttempts
  alias Ixway.MCP.{OAuthClients, Tokens}
  alias IxwayWeb.MCP.OAuth
  alias Plug.Conn.Utils

  @code_salt "control MCP authorization code v1"
  @refresh_salt "control MCP refresh credential v1"
  @code_seconds 120
  @refresh_seconds 2_592_000

  @doc "Publishes the protected resource metadata for this instance when OAuth is enabled."
  @spec resource_metadata(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def resource_metadata(conn, _params), do: metadata(conn, &OAuth.resource_metadata/1)

  @doc "Publishes the authorization server's discovery document when OAuth is enabled."
  @spec server_metadata(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def server_metadata(conn, _params), do: metadata(conn, &OAuth.server_metadata/1)

  defp metadata(conn, document) do
    if issuer = OAuth.issuer() do
      conn |> put_resp_header("cache-control", "no-cache") |> json(document.(issuer))
    else
      send_resp(conn, 404, "")
    end
  end

  @doc false
  @spec code(conn :: Plug.Conn.t(), authorization :: map()) :: String.t()
  def code(conn, authorization) do
    Plug.Crypto.encrypt(conn.secret_key_base, @code_salt, authorization, max_age: @code_seconds)
  end

  @doc "Exchanges an eligible authorization code or refresh credential for client tokens."
  @spec token(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def token(conn, _params) do
    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("pragma", "no-cache")

    with resource when is_binary(resource) <- OAuth.resource(),
         :ok <- check_form(conn),
         :ok <- allow_exchange(conn.assigns.auth_source),
         :ok <- check_client(conn, conn.body_params),
         {:ok, credentials} <- exchange(conn.secret_key_base, conn.body_params, resource) do
      json(conn, token_response(conn.secret_key_base, credentials))
    else
      nil ->
        send_resp(conn, 404, "")

      {:error, :rate_limit} ->
        conn |> put_status(429) |> json(%{error: "temporarily_unavailable"})

      {:error, error} ->
        conn |> put_status(400) |> json(%{error: error})
    end
  end

  defp check_form(conn) do
    with [type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "x-www-form-urlencoded", _} <- Utils.media_type(type),
         "" <- conn.query_string do
      :ok
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp allow_exchange(source) do
    if AuthAttempts.allow?(:mcp_oauth_exchange, source), do: :ok, else: {:error, :rate_limit}
  end

  defp check_client(conn, params) do
    if OAuthClients.known?(params["client_id"]) and get_req_header(conn, "authorization") == [] and
         Map.keys(params) --
           ~w(grant_type client_id code code_verifier redirect_uri refresh_token resource) == [] do
      :ok
    else
      {:error, :invalid_client}
    end
  end

  defp exchange(secret, %{"grant_type" => "authorization_code"} = params, resource) do
    with %{"client_id" => client_id, "redirect_uri" => redirect, "resource" => ^resource} <-
           params,
         {:ok, %{client_id: ^client_id, redirect_uri: ^redirect, resource: ^resource} = grant} <-
           decode(secret, @code_salt, params["code"], @code_seconds),
         true <- OAuthClients.known?(client_id, redirect),
         true <- verified?(params["code_verifier"], grant.challenge) do
      scope = Access.scope(%{id: grant.user_id, auth_session_id: grant.session_id})
      attrs = %{name: grant.name, scopes: grant.scopes, all_projects: true}
      Tokens.create_oauth(scope, attrs, grant)
    else
      _ -> {:error, :invalid_grant}
    end
  end

  defp exchange(
         secret,
         %{"grant_type" => "refresh_token", "client_id" => client_id} = params,
         resource
       ) do
    with true <- Map.get(params, "resource", resource) == resource,
         {:ok, grant} <- decode(secret, @refresh_salt, params["refresh_token"], @refresh_seconds) do
      Tokens.refresh_oauth(grant, client_id, resource)
    else
      _ -> {:error, :invalid_grant}
    end
  end

  defp exchange(_secret, %{"grant_type" => _}, _resource), do: {:error, :unsupported_grant_type}
  defp exchange(_secret, _params, _resource), do: {:error, :invalid_request}

  defp verified?(verifier, challenge)
       when is_binary(verifier) and byte_size(verifier) in 43..128 do
    Regex.match?(~r/\A[A-Za-z0-9._~-]+\z/, verifier) and
      Plug.Crypto.secure_compare(
        :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false),
        challenge
      )
  end

  defp verified?(_verifier, _challenge), do: false

  defp decode(secret, salt, credential, max_age)
       when is_binary(credential) and byte_size(credential) <= 2_048,
       do: Plug.Crypto.decrypt(secret, salt, credential, max_age: max_age)

  defp decode(_secret, _salt, _credential, _max_age), do: :error

  defp token_response(secret, credentials) do
    refresh =
      Plug.Crypto.encrypt(secret, @refresh_salt, credentials.refresh, max_age: @refresh_seconds)

    %{
      token_type: "Bearer",
      access_token: credentials.access_token,
      refresh_token: refresh,
      expires_in: credentials.expires_in,
      scope: credentials.scopes
    }
  end
end
