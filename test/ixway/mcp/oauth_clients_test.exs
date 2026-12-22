defmodule Ixway.MCP.OAuthClientsTest do
  use ExUnit.Case, async: false
  import Plug.Conn

  alias Ixway.MCP.OAuthClients

  @client "https://claude.ai/oauth/mcp-oauth-client-metadata"
  @redirect "https://claude.ai/api/mcp/auth_callback"
  @document %{
    client_id: @client,
    redirect_uris: [@redirect],
    grant_types: ["authorization_code"],
    response_types: ["code"],
    token_endpoint_auth_method: "none"
  }

  setup do
    previous = Application.fetch_env(:ixway, :mcp_oauth_client_request)

    on_exit(fn ->
      case previous do
        {:ok, opts} -> Application.put_env(:ixway, :mcp_oauth_client_request, opts)
        :error -> Application.delete_env(:ixway, :mcp_oauth_client_request)
      end
    end)
  end

  test "a real HTTP response is accepted within the byte cap and refused above it" do
    parent = self()

    plug = fn conn, _opts ->
      send(parent, {:metadata_request, conn.request_path})

      document =
        if conn.request_path == "/large",
          do: Map.put(@document, :extra, String.duplicate("x", 17_000)),
          else: @document

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(document))
    end

    server = start_supervised!({Bandit, plug: plug, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"

    # Replace the destination and transport to reach the disposable HTTP
    # fixture. The production collector and decoder consume its wire response.
    Application.put_env(:ixway, :mcp_oauth_client_request,
      url: url <> "/small",
      connect_options: []
    )

    assert {:ok, "Claude"} = OAuthClients.verify(@client, @redirect)
    assert_received {:metadata_request, "/small"}

    Application.put_env(:ixway, :mcp_oauth_client_request,
      url: url <> "/large",
      connect_options: []
    )

    assert :error = OAuthClients.verify(@client, @redirect)
    assert_received {:metadata_request, "/large"}
  end

  test "a private resolution is refused before the production HTTPS transport opens a socket" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    opts = [url: "https://localhost:#{port}"]

    try do
      # The unguarded client reaches the listener, even though the listener
      # closes the connection before the TLS handshake can finish.
      Application.put_env(:ixway, :mcp_oauth_client_request, opts ++ [connect_options: []])
      unguarded = Task.async(fn -> OAuthClients.verify(@client, @redirect) end)
      {:ok, accepted} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(accepted)
      assert :error = Task.await(unguarded, 2_000)

      Application.put_env(:ixway, :mcp_oauth_client_request, opts)
      assert :error = OAuthClients.verify(@client, @redirect)
      assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
    after
      :gen_tcp.close(listener)
    end
  end
end
