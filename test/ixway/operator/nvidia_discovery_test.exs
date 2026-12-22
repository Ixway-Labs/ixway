defmodule Ixway.Operator.NvidiaDiscoveryTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.ModelDiscovery

  @chat "nvidia/llama-3.1-nemotron-70b-instruct"
  @unknown "example/new-chat-model"

  setup do
    owner = self()

    plug = fn conn, _opts ->
      send(owner, {:nvidia_discovery, conn.request_path, conn.req_headers})

      case conn.request_path do
        "/v1/models" ->
          body = %{
            data:
              Enum.map(
                [@chat, @unknown, "baai/bge-m3", "black-forest-labs/flux.1-dev", "unknown/image"],
                &%{id: &1}
              )
          }

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(body))

        _ ->
          Plug.Conn.send_resp(conn, 401, ~s({"error":"invalid credential"}))
      end
    end

    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}"}
  end

  test "hosted discovery uses saved Bearer auth and filters non-chat and unclassified inventory",
       %{
         url: url
       } do
    backend = backend(url <> "/v1", [@unknown])

    assert {:ok, %{outcome: :discovered, models: models, warning: nil}} =
             ModelDiscovery.discover(backend)

    assert Enum.sort(Enum.map(models, & &1.id)) == Enum.sort([@chat, @unknown])
    assert %{source: "Unknown", capabilities: []} = Enum.find(models, &(&1.id == @unknown))

    assert %{source: "Bundled catalogue", capabilities: caps} =
             Enum.find(models, &(&1.id == @chat))

    assert "completion" in caps
    assert_receive {:nvidia_discovery, "/v1/models", headers}
    assert {"authorization", "Bearer nvidia-synthetic-private-token"} in headers
    refute Enum.any?(headers, fn {name, _} -> name == "x-api-key" end)
  end

  test "failed discovery keeps chat catalogue provenance without claiming account access", %{
    url: url
  } do
    assert {:ok, %{outcome: :failed, warning: warning, models: models} = result} =
             ModelDiscovery.discover(backend(url <> "/unauthorized/v1", [@unknown]))

    ids = Enum.map(models, & &1.id)
    assert @chat in ids
    assert @unknown in ids
    refute "baai/bge-m3" in ids
    refute "black-forest-labs/flux.1-dev" in ids
    assert warning =~ "rejected the API key (401)"
    assert warning =~ "not checked"
    refute inspect(result) =~ "nvidia-synthetic-private-token"
  end

  test "provider-native discovery uses the same versioned endpoint", %{url: url} do
    backend = %{backend(url <> "/v1", [@chat]) | dialect: nil, base_url: url <> "/v1"}
    assert {:ok, %{outcome: :discovered}} = ModelDiscovery.discover(backend)
    assert_receive {:nvidia_discovery, "/v1/models", _headers}
  end

  defp backend(url, models) do
    Backend.from_config!(%{
      id: "nvidia-discovery-contract",
      provider: :nvidia,
      dialect: :openai_chat,
      base_url: url,
      auth: {:bearer, "nvidia-synthetic-private-token"},
      models: models
    })
  end
end
