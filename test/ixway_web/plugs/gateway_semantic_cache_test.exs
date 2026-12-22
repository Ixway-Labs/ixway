defmodule IxwayWeb.Plugs.GatewaySemanticCacheTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo
  alias Ixway.SemanticCache
  alias IxwayWeb.Plugs.Gateway

  defmodule Embedder do
    @behaviour Ixway.SemanticCache.Embedder

    @impl true
    def embed(_text), do: {:ok, [1.0], %{cost_micro: 3, artifact_generation: "test-v1"}}
  end

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    semantic = Application.get_env(:ixway, SemanticCache)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "semantic-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["claude-semantic-test"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      declared_capabilities: [],
      intent_mappings: [],
      baseline: nil,
      raw_capture: true
    )

    Application.put_env(:ixway, SemanticCache,
      enabled: true,
      evidence_override: true,
      version: "semantic-test-v1",
      threshold: 0.99,
      lookup_timeout_ms: 25,
      max_candidates: 8,
      embedder: Embedder
    )

    Registry.reload()
    SemanticCache.reset()

    on_exit(fn ->
      # Gateway.call/2 emits asynchronously. Finish its storage while this
      # test still owns the shared sandbox, before restoring runtime settings.
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Application.put_env(:ixway, SemanticCache, semantic)
      Registry.reload()
      SemanticCache.reset()
    end)

    %{stub: stub}
  end

  test "the gateway exact lane works without an embedding service or semantic artifact" do
    config = Application.fetch_env!(:ixway, SemanticCache)

    Application.put_env(
      :ixway,
      SemanticCache,
      Keyword.merge(config, embedder: nil, evidence_override: false, evidence: nil)
    )

    {:ok, _, token} = Keys.create_key(%{name: "exact-without-embedder"})
    assert request(token).status == 200
    assert_receive {:stub_hit, _, _}
    :sys.get_state(SemanticCache)
    hit = request(token)
    assert hit.status == 200
    assert get_resp_header(hit, "x-ixway-semantic-cache") == ["hit"]
    refute_receive {:stub_hit, _, _}, 30
  end

  test "client-supplied provider credentials stay outside the replay account contract" do
    config = Application.fetch_env!(:ixway, Ixway.Gateway)
    [backend] = config[:backends]

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(config, :backends, [Map.put(backend, :auth, :client_passthrough)])
    )

    Registry.reload()
    {:ok, _, token} = Keys.create_key(%{name: "client-account-replay-refused"})

    for _ <- 1..2 do
      response = request(token)
      assert response.status == 200
      assert get_resp_header(response, "x-ixway-semantic-cache") == []
      assert_receive {:stub_hit, _, _}
    end
  end

  test "a non-stream exact hit bypasses the provider and discloses the cache" do
    {:ok, _key, token} = Keys.create_key(%{name: "semantic-cache-key"})
    first = request(token)
    assert first.status == 200
    assert_receive {:stub_hit, "happy-json", _request}

    SemanticCache.sync()
    Observe.sync()

    second = request(token)
    assert second.status == 200
    assert get_resp_header(second, "x-ixway-semantic-cache") == ["hit"]
    Observe.sync()
    [source_id] = get_resp_header(first, "x-ixway-request-id")
    [hit_id] = get_resp_header(second, "x-ixway-request-id")
    refute source_id == hit_id
    row = Repo.get!(RequestRecord, hit_id)
    assert row.routing_decision["semantic_cache"]["source_request_id"] == source_id
    assert is_map(row.routing_decision["semantic_cache"]["source_usage"])
    assert row.usage["input_tokens"] == 0
    assert row.usage["output_tokens"] == 0
    refute_receive {:stub_hit, _, _}, 50
  end

  test "a legacy cached structured refusal cannot suppress a fresh provider attempt" do
    {:ok, _, token} = Keys.create_key(%{name: "cached-refusal"})
    assert request(token).status == 200
    assert_receive {:stub_hit, "happy-json", _}
    SemanticCache.sync()
    [{{:exact, _}, entry}] = :ets.match_object(SemanticCache.Entries, {{:exact, :_}, :_})

    refused =
      entry.response.body
      |> Jason.decode!()
      |> Map.put("stop_reason", "refusal")
      |> Jason.encode!()

    assert :ok =
             SemanticCache.put_sync(entry.identity, "reset my password", %{
               entry.response
               | body: refused
             })

    response = request(token)
    assert response.status == 200
    assert get_resp_header(response, "x-ixway-semantic-cache") == []
    assert_receive {:stub_hit, "happy-json", _}
    refute Jason.decode!(response.resp_body)["stop_reason"] == "refusal"
  end

  test "different inline image bytes cannot exact-hit" do
    {:ok, _key, token} = Keys.create_key(%{name: "cache-image-key"})
    fixtures = File.read!("test/fixtures/local_inference/request_pairs.json") |> Jason.decode!()

    for name <- ["anthropic_image_a", "anthropic_image_b"] do
      response = request(token, fixtures[name])
      assert response.status == 200
      assert get_resp_header(response, "x-ixway-semantic-cache") == []
      assert_receive {:stub_hit, "happy-json", _}
      SemanticCache.sync()
    end
  end

  test "a mutable image URL cannot become a reusable exact entry" do
    {:ok, _key, token} = Keys.create_key(%{name: "cache-url-key"})

    body = %{
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{
              "type" => "image",
              "source" => %{"type" => "url", "url" => "https://example.invalid/same"}
            }
          ]
        }
      ]
    }

    for _ <- 1..2 do
      assert request(token, body).status == 200
      assert_receive {:stub_hit, "happy-json", _}
      SemanticCache.sync()
    end

    assert :ets.info(Ixway.SemanticCache.Entries, :size) == 0
  end

  test "revoking a key prevents a cached response" do
    {:ok, key, token} = Keys.create_key(%{name: "cache-revoked-key"})
    assert request(token).status == 200
    assert_receive {:stub_hit, "happy-json", _}
    SemanticCache.sync()
    assert {:ok, _} = Keys.revoke_key(key.name)
    assert request(token).status == 401
    refute_receive {:stub_hit, _, _}, 50
  end

  test "a qualified credential cannot escape its missing grant through an explicit route" do
    {:ok, _key, token} = Keys.create_key(%{name: "cache-qualified-key", status: "qualified"})
    response = request(token)
    assert response.status == 403
    assert response.resp_body =~ "qualification_authority_unavailable"
    refute_receive {:stub_hit, _, _}, 50
    Observe.sync()
    assert Ixway.Repo.aggregate(Ixway.Observe.RequestRecord, :count) == 1
  end

  test "even a populated exact entry cannot satisfy a qualified key without current authority" do
    {:ok, _ordinary, token} = Keys.create_key(%{name: "cache-ordinary-source"})
    assert request(token).status == 200
    assert_receive {:stub_hit, "happy-json", _}
    SemanticCache.sync()

    [{{:exact, _hash}, entry}] =
      :ets.match_object(Ixway.SemanticCache.Entries, {{:exact, :_}, :_})

    {:ok, qualified, strict_token} =
      Keys.create_key(%{name: "cache-qualified-seeded", status: "qualified"})

    identity = %{entry.identity | tenant: qualified.id}
    assert :ok = SemanticCache.put_sync(identity, "reset my password", entry.response)

    response = request(strict_token)
    assert response.status == 403
    assert get_resp_header(response, "x-ixway-semantic-cache") == []
    refute_receive {:stub_hit, _, _}, 50
  end

  test "an image request reaches no positively declared text-only backend over HTTP" do
    config = Application.fetch_env!(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(config, :declared_capabilities, [
        %{
          backend: "semantic-stub",
          model: "claude-semantic-test",
          capabilities: [:tools, :completion]
        }
      ])
    )

    Registry.reload()
    {:ok, _key, token} = Keys.create_key(%{name: "image-excluded-key"})

    pid =
      start_supervised!({Bandit, plug: Gateway, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)

    body =
      File.read!("test/fixtures/local_inference/request_pairs.json")
      |> Jason.decode!()
      |> Map.fetch!("chat_image")

    response =
      Req.post!("http://127.0.0.1:#{port}/v1/chat/completions",
        json: Map.put(body, "model", "claude-semantic-test"),
        headers: [{"authorization", "Bearer " <> token}],
        retry: false
      )

    assert response.status in [400, 404, 503]
    refute_receive {:stub_hit, _, _}, 50
    Observe.sync()
    assert Ixway.Repo.aggregate(Ixway.Observe.RequestRecord, :count) == 1
  end

  test "protocol header changes cannot reuse an exact cached response" do
    {:ok, _key, token} = Keys.create_key(%{name: "cache-protocol-key"})

    for version <- ["2023-06-01", "future-version"] do
      body =
        Jason.encode!(%{
          "model" => "claude-semantic-test",
          "max_tokens" => 32,
          "messages" => [%{"role" => "user", "content" => "same body"}]
        })

      response =
        conn(:post, "/v1/messages", body)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("anthropic-version", version)
        |> put_req_header("x-api-key", token)
        |> Gateway.call([])

      assert response.status == 200
      assert get_resp_header(response, "x-ixway-semantic-cache") == []
      assert_receive {:stub_hit, "happy-json", _}
      SemanticCache.sync()
    end
  end

  defp request(token, overrides \\ %{}) do
    body =
      Map.merge(
        %{
          "model" => "claude-semantic-test",
          "max_tokens" => 32,
          "stream" => false,
          "messages" => [%{"role" => "user", "content" => "reset my password"}]
        },
        overrides
      )
      |> Map.put("model", "claude-semantic-test")
      |> Jason.encode!()

    conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> Gateway.call([])
  end
end
