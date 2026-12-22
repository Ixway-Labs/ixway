defmodule IxwayWeb.Plugs.GatewayCredentialsTest do
  @moduledoc """
  Credential handling on the way upstream — the OAuth Pro/Max pass-through path
  (`auth: :client_passthrough`) had no coverage, and two defects lived there:
  each credential header was sent twice (a 401 on any upstream that joins
  duplicates), and the ixway virtual key itself was relayed to the model
  provider.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{InternalAuth, Keys, Registry}
  alias Ixway.Observe
  alias IxwayWeb.Plugs.Gateway

  setup do
    on_exit(fn -> Observe.sync() end)
    stub = StubProvider.start(notify: self())
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "passthrough-auth",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :client_passthrough,
          models: ["claude-cred-test", "claude-shared-test"],
          priority: 10
        },
        %{
          id: "own-auth",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["claude-own-auth-test", "claude-shared-test"],
          priority: 10
        },
        %{
          id: "no-credential",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: {:api_key, {:env, "IXWAY_ABSENT_CREDENTIAL_TEST"}},
          models: ["claude-no-credential-test"],
          priority: 10
        }
      ],
      aliases: [
        %{
          name: "claude-client-only",
          targets: [%{backend: "passthrough-auth", model: "claude-cred-test"}]
        },
        %{
          name: "claude-mixed-auth",
          targets: [
            %{backend: "passthrough-auth", model: "claude-cred-test"},
            %{backend: "own-auth", model: "claude-own-auth-test"}
          ]
        }
      ],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "cred-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp request(model, headers) do
    body =
      Jason.encode!(%{"model" => model, "max_tokens" => 8, "stream" => false, "messages" => []})

    Enum.reduce(headers, conn(:post, "/v1/messages", body), fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
    |> put_req_header("content-type", "application/json")
    |> Gateway.call([])
  end

  defp upstream_headers do
    assert_receive {:stub_hit, _scenario, %{headers: headers}}
    headers
  end

  test "provider-specific credential headers are stripped for server-owned auth and forwarded once for client auth",
       %{token: token} do
    for header <- ~w(x-goog-api-key api-key xi-api-key) do
      conn =
        request("claude-own-auth-test", [
          {"x-ixway-key", token},
          {header, "synthetic-client-secret"}
        ])

      assert conn.status == 200
      refute Enum.any?(upstream_headers(), fn {name, _} -> name == header end)

      conn =
        request("claude-cred-test", [{"x-ixway-key", token}, {header, "synthetic-client-secret"}])

      assert conn.status == 200

      assert Enum.filter(upstream_headers(), fn {name, _} -> name == header end) == [
               {header, "synthetic-client-secret"}
             ]

      conn = request("claude-cred-test", [{"x-ixway-key", token}, {header, token}])
      assert conn.status == 200
      headers = upstream_headers()
      refute Enum.any?(headers, fn {name, _} -> name == header end)
      refute inspect(headers) =~ token
    end
  end

  test "model discovery excludes client-auth-only routes for an Ixway key alone", %{
    token: token
  } do
    conn =
      conn(:get, "/v1/models")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Gateway.call([])

    assert conn.status == 200
    entries = Jason.decode!(conn.resp_body)["data"] |> Map.new(&{&1["id"], &1})

    refute Map.has_key?(entries, "claude-cred-test")
    refute Map.has_key?(entries, "claude-client-only")
    refute Map.has_key?(entries, "claude-no-credential-test")
    assert Map.has_key?(entries, "claude-own-auth-test")
    assert Map.has_key?(entries, "claude-shared-test")

    assert get_in(entries, [
             "claude-mixed-auth",
             "ixway_resilience",
             "pre_first_byte_failover_possible"
           ]) == false
  end

  test "model discovery includes client-auth routes only with a separate provider credential", %{
    token: token
  } do
    conn =
      conn(:get, "/v1/models")
      |> put_req_header("x-ixway-key", token)
      |> put_req_header("authorization", "Bearer oauth-user-token")
      |> Gateway.call([])

    assert conn.status == 200
    entries = Jason.decode!(conn.resp_body)["data"] |> Map.new(&{&1["id"], &1})

    assert Map.has_key?(entries, "claude-cred-test")
    assert Map.has_key?(entries, "claude-client-only")

    assert get_in(entries, [
             "claude-mixed-auth",
             "ixway_resilience",
             "pre_first_byte_failover_possible"
           ]) == true
  end

  test "a second Ixway key is not a provider credential for model discovery", %{token: token} do
    {:ok, _other_key, other_token} = Keys.create_key(%{name: "other-catalogue-key"})

    conn =
      conn(:get, "/v1/models")
      |> put_req_header("x-ixway-key", token)
      |> put_req_header("x-api-key", other_token)
      |> Gateway.call([])

    assert conn.status == 200
    ids = Jason.decode!(conn.resp_body)["data"] |> Enum.map(& &1["id"])
    refute "claude-cred-test" in ids
  end

  test "authenticated release dates use only this request's eligible concrete targets", %{
    token: token
  } do
    config = Application.fetch_env!(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      config
      |> Keyword.put(:backends, [
        %{
          id: "openai-api",
          provider: :openai,
          base_url: "https://api.openai.com",
          auth: :none,
          models: ["gpt-6-sol"]
        },
        %{
          id: "unknown-passthrough",
          dialect: :responses,
          base_url: "https://example.com",
          auth: :client_passthrough,
          models: ["gpt-6-sol"]
        }
      ])
      |> Keyword.put(:aliases, [])
    )

    Registry.reload()

    key_only =
      conn(:get, "/v1/models")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Gateway.call([])

    assert key_only.status == 200
    entries = Jason.decode!(key_only.resp_body)["data"] |> Map.new(&{&1["id"], &1})
    assert entries["gpt-6-sol"]["ixway_release_date"] == "2026-09-22"

    with_provider_auth =
      conn(:get, "/v1/models")
      |> put_req_header("x-ixway-key", token)
      |> put_req_header("authorization", "Bearer provider-token")
      |> Gateway.call([])

    assert with_provider_auth.status == 200
    entries = Jason.decode!(with_provider_auth.resp_body)["data"] |> Map.new(&{&1["id"], &1})
    refute Map.has_key?(entries["gpt-6-sol"], "ixway_release_date")
    assert entries["openai:gpt-6-sol"]["ixway_release_date"] == "2026-09-22"
  end

  test "client_passthrough forwards the caller's credential exactly once", %{token: token} do
    conn =
      request("claude-cred-test", [
        {"x-ixway-key", token},
        {"authorization", "Bearer oauth-user-token"},
        {"anthropic-beta", "oauth-2025-04-20"}
      ])

    assert conn.status == 200
    headers = upstream_headers()

    assert Enum.count(headers, fn {name, _v} -> name == "authorization" end) == 1
    assert {"authorization", "Bearer oauth-user-token"} in headers
    # The beta header must ride along verbatim, or the OAuth session 401s.
    assert {"anthropic-beta", "oauth-2025-04-20"} in headers
  end

  test "the ixway virtual key is never relayed to the provider", %{token: token} do
    # A client that authenticates with the gateway key in the same header the
    # provider reads must not have that key forwarded upstream.
    conn = request("claude-cred-test", [{"x-api-key", token}])
    assert conn.status == 200

    values = for {_name, value} <- upstream_headers(), do: value
    refute token in values
    refute ("Bearer " <> token) in values
  end

  test "a gateway key under any casing of the Bearer scheme is never relayed", %{token: token} do
    # The scheme is case-insensitive (RFC 7235), so `bearer <key>` must be
    # recognised as the gateway key exactly like `Bearer <key>`.
    for scheme <- ["bearer", "BEARER", "bEaReR"] do
      conn =
        request("claude-cred-test", [
          {"x-ixway-key", token},
          {"authorization", scheme <> " " <> token}
        ])

      assert conn.status == 200

      values = for {_name, value} <- upstream_headers(), do: value
      refute Enum.any?(values, &String.contains?(&1, token))
    end
  end

  test "a provider credential under a lowercase bearer scheme is still relayed", %{token: token} do
    conn =
      request("claude-cred-test", [
        {"x-ixway-key", token},
        {"authorization", "bearer oauth-user-token"}
      ])

    assert conn.status == 200
    assert {"authorization", "bearer oauth-user-token"} in upstream_headers()
  end

  test "an unconfigured credential is a gateway fault, not a missing model", %{token: token} do
    # A 404 here is a lie the client acts on: Claude Code reads it as "that
    # model may not exist or you may not have access" and sends the operator
    # hunting through /model, when no model would have worked — the fault is
    # in the gateway's own config and only the operator can fix it.
    refute System.get_env("IXWAY_ABSENT_CREDENTIAL_TEST")

    conn = request("claude-no-credential-test", [{"x-ixway-key", token}])

    assert conn.status == 500
    assert Jason.decode!(conn.resp_body)["error"]["type"] == "api_error"
  end

  test "a backend with its own credentials never sees the caller's headers", %{token: token} do
    conn =
      request("claude-own-auth-test", [
        {"x-ixway-key", token},
        {"authorization", "Bearer user-secret"}
      ])

    assert conn.status == 200
    headers = upstream_headers()

    refute Enum.any?(headers, fn {name, _value} -> name in ["authorization", "x-api-key"] end)
  end

  test "headers a proxy in front of the gateway added are not relayed to the provider", %{
    token: token
  } do
    # Cloudflare and Traefik stamp every request with the client's address,
    # country and an internal pod name. They describe the hop into ixway, so
    # relaying them hands a provider each end user's IP — and `cdn-loop`
    # tells a Cloudflare-fronted provider the request already crossed
    # Cloudflare once.
    proxy_headers = [
      {"cf-connecting-ip", "203.0.113.7"},
      {"cf-ipcountry", "US"},
      {"cf-ray", "0000000000000000-TEST"},
      {"cf-visitor", ~s({"scheme":"https"})},
      {"cf-access-jwt-assertion", "eyJ.edge.identity"},
      {"cdn-loop", "cloudflare; loops=1"},
      {"true-client-ip", "203.0.113.7"},
      {"x-forwarded-for", "203.0.113.7, 10.0.0.5"},
      {"x-forwarded-proto", "https"},
      {"x-forwarded-host", "ixway.example.com"},
      {"x-forwarded-server", "traefik-test"},
      {"x-real-ip", "203.0.113.7"},
      {"forwarded", "for=203.0.113.7;proto=https"},
      {"via", "1.1 traefik"}
    ]

    conn =
      request(
        "claude-cred-test",
        [
          {"x-ixway-key", token},
          {"authorization", "Bearer oauth-user-token"},
          {"cf-aig-cache-ttl", "60"}
        ] ++ proxy_headers
      )

    assert conn.status == 200
    names = for {name, _value} <- upstream_headers(), do: name

    for {name, _value} <- proxy_headers, do: refute(name in names, "#{name} reached the provider")
    # A header the client meant for a Cloudflare-hosted upstream is the
    # client's, not the edge's, and still rides along.
    assert "cf-aig-cache-ttl" in names
  end

  test "same-node role assertions authenticate without a plaintext virtual key" do
    name = "internal-extraction-#{System.unique_integer([:positive])}"
    {:ok, _key, _discarded_token} = Keys.create_key(%{name: name, role: "extraction"})
    on_exit(fn -> Keys.revoke_key(name) end)

    response = request("claude-own-auth-test", InternalAuth.headers("extraction"))
    assert response.status == 200

    upstream = upstream_headers()

    refute Enum.any?(upstream, fn {header, _value} ->
             String.starts_with?(header, "x-ixway-internal-")
           end)

    body = Jason.encode!(%{"model" => "claude-own-auth-test", "messages" => []})

    remote =
      Enum.reduce(
        InternalAuth.headers("extraction"),
        conn(:post, "/v1/messages", body),
        fn {header, value}, request -> put_req_header(request, header, value) end
      )
      |> Map.put(:remote_ip, {10, 0, 0, 8})
      |> put_req_header("content-type", "application/json")
      |> Gateway.call([])

    assert remote.status == 401
  end
end
