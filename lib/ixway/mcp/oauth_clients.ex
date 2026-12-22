defmodule Ixway.MCP.OAuthClients do
  @moduledoc """
  The published OAuth clients supported by the control MCP (ADR-0281).

  Match the known identity and callback before fetching anything. The fetched
  document must independently confirm the exact identity, redirect and public
  client support. It supplies no URLs for the server to fetch and no display
  name for the consent screen.
  """

  alias Ixway.{EgressGuard.PublicTCP, Outbound}

  @clients %{
    "https://claude.ai/oauth/mcp-oauth-client-metadata" =>
      {"Claude", "https://claude.ai/api/mcp/auth_callback"},
    "https://chatgpt.com/oauth/client.json" =>
      {"ChatGPT", "https://chatgpt.com/connector_platform_oauth_redirect"}
  }

  @doc "Verify that a registered identity currently publishes the requested callback."
  @spec verify(term(), term()) :: {:ok, String.t()} | :error
  def verify(client_id, redirect_uri) do
    with {name, ^redirect_uri} <- Map.get(@clients, client_id),
         {:ok, %Req.Response{status: 200, body: body}} <- fetch(client_id),
         %{"client_id" => ^client_id, "redirect_uris" => redirects} when is_list(redirects) <-
           body,
         true <- redirect_uri in redirects,
         true <- accepts_public_client?(body),
         true <- supports_code?(body) do
      {:ok, name}
    else
      _ -> :error
    end
  end

  @doc "Whether the exact client and redirect are enabled independently of fetched metadata."
  @spec known?(term(), term()) :: boolean()
  def known?(client_id, redirect_uri),
    do: match?({_, ^redirect_uri}, Map.get(@clients, client_id))

  @doc "Whether a verified grant's client remains supported."
  @spec known?(term()) :: boolean()
  def known?(client_id), do: Map.has_key?(@clients, client_id)

  defp accepts_public_client?(%{"token_endpoint_auth_methods_supported" => methods}),
    do: is_list(methods) and "none" in methods

  defp accepts_public_client?(body), do: body["token_endpoint_auth_method"] == "none"

  defp supports_code?(body) do
    is_list(body["grant_types"]) and "authorization_code" in body["grant_types"] and
      is_list(body["response_types"]) and "code" in body["response_types"]
  end

  defp fetch(client_id) do
    Outbound.options(16_384)
    |> Keyword.merge(
      url: client_id,
      headers: [{"accept", "application/json"}, {"accept-encoding", "identity"}],
      compressed: false,
      connect_options: [timeout: 2_000, transport_opts: [tcp_module: PublicTCP]],
      receive_timeout: 3_000,
      retry: false
    )
    |> Keyword.merge(Application.get_env(:ixway, :mcp_oauth_client_request, []))
    |> Req.get()
    |> Outbound.finish()
  end
end
