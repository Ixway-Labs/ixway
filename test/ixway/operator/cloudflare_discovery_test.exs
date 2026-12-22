defmodule Ixway.Operator.CloudflareDiscoveryTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.{GatewayConfig, GatewayEditor, ModelDiscovery}

  @model "@cf/openai/gpt-oss-20b"
  @account "0123456789abcdef0123456789abcdef"

  setup do
    owner = self()

    plug = fn conn, _ ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(owner, {:discovery, conn.request_path, conn.query_params, conn.req_headers})
      page = conn.query_params["page"]

      rows =
        if page == "1" or String.starts_with?(conn.request_path, "/many"),
          do: List.duplicate(row(@model, "Text Generation"), 100),
          else: [
            row("@cf/example/new-chat", "Text Generation"),
            row("image/model", "Text-to-Image")
          ]

      body =
        if String.starts_with?(conn.request_path, "/bad"),
          do: %{"success" => false, "errors" => [%{"code" => 1}], "result" => rows},
          else: %{"success" => true, "errors" => [], "result" => rows}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(body))
    end

    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}"}
  end

  test "account form derives endpoint, validates ID, and round trips full IDs" do
    params = %{
      "id" => "workers-ai",
      "provider" => "cloudflare_workers_ai",
      "account_id" => @account,
      "dialect" => "openai_chat",
      "engine" => "cloud",
      "models" => @model,
      "auth" => "env",
      "credential_env" => "CLOUDFLARE_API_TOKEN"
    }

    assert {:ok, doc} = GatewayEditor.add_backend(%{}, params)

    backend =
      doc["backends"] |> hd() |> GatewayConfig.runtime_backend!() |> Backend.from_config!()

    assert backend.provider == :cloudflare_workers_ai
    assert backend.base_url == "https://api.cloudflare.com/client/v4/accounts/#{@account}/ai"
    assert backend.models == [@model]
    assert backend.auth == {:bearer, {:env, "CLOUDFLARE_API_TOKEN"}}

    assert {:error, message} =
             GatewayEditor.add_backend(%{}, Map.put(params, "account_id", "invalid"))

    assert message =~ "Cloudflare Account ID"
    assert {:error, _} = GatewayEditor.add_backend(%{}, Map.put(params, "account_id", ""))
  end

  test "search uses bearer auth, task filter, bounded pages, and full model names", %{url: url} do
    for dialect <- [:openai_chat, nil] do
      assert {:ok, %{outcome: :discovered, models: models}} =
               ModelDiscovery.discover(backend(url, dialect))

      assert Enum.sort(Enum.map(models, & &1.id)) == Enum.sort([@model, "@cf/example/new-chat"])

      assert_receive {:discovery, "/models/search",
                      %{"page" => "1", "per_page" => "100", "task" => "Text Generation"}, headers}

      assert {"authorization", "Bearer synthetic-token"} in headers
      assert_receive {:discovery, "/models/search", %{"page" => "2"}, _}
    end
  end

  test "discovery stops after four full pages and reports a partial list", %{url: url} do
    assert {:ok, %{outcome: :discovered, partial: true}} =
             ModelDiscovery.discover(backend(url <> "/many", :openai_chat))

    for page <- ~w(1 2 3 4),
        do: assert_receive({:discovery, "/many/models/search", %{"page" => ^page}, _})

    refute_received {:discovery, _, _, _}
  end

  test "an unsuccessful REST envelope is not a successful account check", %{url: url} do
    assert {:ok, %{outcome: :failed, warning: warning, models: models}} =
             ModelDiscovery.discover(backend(url <> "/bad", :openai_chat))

    assert @model in Enum.map(models, & &1.id)
    assert warning =~ "not checked"
    refute warning =~ "synthetic-token"
  end

  defp row(name, task), do: %{"name" => name, "task" => %{"name" => task}}

  defp backend(url, dialect),
    do:
      Backend.from_config!(%{
        id: "workers-ai",
        provider: :cloudflare_workers_ai,
        dialect: dialect,
        base_url: url <> "/v1",
        models: [@model],
        auth: {:bearer, "synthetic-token"}
      })
end
