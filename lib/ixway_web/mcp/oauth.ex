defmodule IxwayWeb.MCP.OAuth do
  @moduledoc "Discovery and resource identity for the control MCP authorization server."

  import Plug.Conn, only: [halt: 1, put_resp_header: 3, send_resp: 3]

  alias Ixway.{Commands, MCP}
  alias Ixway.Operator.Settings
  alias IxwayWeb.Endpoint

  @resource_path "/api/mcp"
  @metadata_path "/.well-known/oauth-protected-resource/api/mcp"
  @authorize_path "/users/mcp/authorize"
  @token_path "/oauth/mcp/token"

  @doc "The configured HTTPS issuer, or nil when browser OAuth is unavailable."
  @spec issuer() :: String.t() | nil
  def issuer do
    with %URI{scheme: "https", host: host} when is_binary(host) <- Endpoint.struct_url(),
         true <- Commands.writable?() and Settings.control_mcp_oauth_enabled?() do
      Endpoint.url()
    else
      _ -> nil
    end
  end

  @doc "Hide all OAuth routes before entering their browser or API pipelines."
  @spec require_enabled(Plug.Conn.t(), term()) :: Plug.Conn.t()
  def require_enabled(conn, _opts) do
    if issuer() do
      conn
    else
      conn |> put_resp_header("cache-control", "no-store") |> send_resp(404, "") |> halt()
    end
  end

  @doc "The exact resource indicator accepted at exchange and on every MCP call."
  @spec resource() :: String.t() | nil
  def resource do
    if issuer = issuer(), do: resource(issuer)
  end

  @doc false
  @spec resource(String.t()) :: String.t()
  def resource(issuer), do: issuer <> @resource_path

  @doc "An OAuth discovery challenge for the control resource."
  @spec challenge() :: String.t()
  def challenge do
    if issuer = issuer() do
      ~s(Bearer realm="ixway-mcp", resource_metadata="#{issuer}#{@metadata_path}")
    else
      ~s(Bearer realm="ixway-mcp")
    end
  end

  @doc "RFC 9728 metadata."
  @spec resource_metadata(String.t()) :: map()
  def resource_metadata(issuer) do
    %{
      resource: resource(issuer),
      authorization_servers: [issuer],
      bearer_methods_supported: ["header"],
      scopes_supported: scopes()
    }
  end

  @doc "RFC 8414 metadata for the supported OAuth subset."
  @spec server_metadata(String.t()) :: map()
  def server_metadata(issuer) do
    %{
      issuer: issuer,
      authorization_endpoint: issuer <> @authorize_path,
      token_endpoint: issuer <> @token_path,
      authorization_response_iss_parameter_supported: true,
      client_id_metadata_document_supported: true,
      token_endpoint_auth_methods_supported: ["none"],
      grant_types_supported: ["authorization_code", "refresh_token"],
      response_types_supported: ["code"],
      response_modes_supported: ["query"],
      code_challenge_methods_supported: ["S256"],
      scopes_supported: scopes()
    }
  end

  defp scopes, do: Enum.map(MCP.grant_scopes(), &MCP.scope_name/1)
end
