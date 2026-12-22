defmodule IxwayWeb.Plugs.GatewayEmbeddingsTest do
  @moduledoc """
  `POST /v1/embeddings` (ADR-0293): a passthrough-only ingress, like legacy
  completions, with its own `openai_embeddings` label.

  What it has to prove: the chat path's auth, routing, failover and
  settlement serve it unchanged; the bytes are the client's going up and the
  provider's coming back; usage prices from the provider's count or stays
  unknown; and its `input` — which shares a key with the Responses
  conversation the walk projects into turns — is captured under the ordinary
  policy but never becomes a thread.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.{Accretion, CaptureBody, Derive, Extract, RawCapture, RequestRecord}
  alias Ixway.OpenAIStubProvider
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.Table
  alias IxwayWeb.Plugs.Gateway

  @model "text-embedding-stub"
  @unpriced_model "text-embedding-unpriced"
  @upstream_key "sk-embed-upstream-0123456789"
  @key_env "IXWAY_TEST_EMBEDDINGS_UPSTREAM_KEY"
  @past ~U[2026-01-01 00:00:00Z]

  setup do
    on_exit(fn -> Observe.sync() end)

    openai = OpenAIStubProvider.start(notify: self())
    limited = OpenAIStubProvider.start(always: "error-429", notify: self())
    no_usage = OpenAIStubProvider.start(always: "embeddings-no-usage")
    anthropic = StubProvider.start(always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)
    System.put_env(@key_env, @upstream_key)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        # Tried first for the failover model, and answers 429.
        %{
          id: "embed-limited",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: limited,
          auth: :none,
          models: ["text-embedding-failover", "text-embedding-limited"],
          priority: 10
        },
        %{
          id: "embed-openai",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: openai,
          auth: {:bearer, {:env, @key_env}},
          models: [@model, @unpriced_model, "text-embedding-failover"],
          priority: 20
        },
        %{
          id: "embed-no-usage",
          dialect: :openai_chat,
          engine: :vllm,
          base_url: no_usage,
          auth: :none,
          models: ["text-embedding-no-usage"],
          priority: 20
        },
        %{
          id: "embed-prefixed",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: openai,
          auth: :none,
          api_prefix: "/v1/openai",
          models: ["text-embedding-prefixed"]
        },
        # Its path override names a chat endpoint, which says nothing about
        # where that server answers embeddings.
        %{
          id: "embed-custom-path",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: openai,
          auth: :none,
          upstream_path: "/custom/chat/completions",
          models: ["text-embedding-custom-path"],
          priority: 20
        },
        %{
          id: "embed-anthropic",
          dialect: :anthropic,
          engine: :cloud,
          base_url: anthropic,
          auth: :none,
          models: ["claude-only-model"],
          priority: 20
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    {:ok, _rows} =
      Table.put_rows([
        %{
          pattern: @model,
          usage_type: "input",
          usd_per_million: "0.02",
          effective_from: @past,
          provenance: "catalog",
          source_ref: "embeddings-test"
        }
      ])

    on_exit(fn ->
      System.delete_env(@key_env)
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "embed-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  # The raw bytes, so a test can state exactly what the client sent.
  defp body(model, input \\ "The food was delicious and the waiter...") do
    ~s({"model": "#{model}",  "input": #{Jason.encode!(input)}})
  end

  defp embed(token, raw_body, opts \\ []) do
    conn = conn(:post, Keyword.get(opts, :path, "/v1/embeddings"), raw_body)

    conn
    |> put_req_header("content-type", "application/json")
    |> then(fn conn ->
      Enum.reduce(Keyword.get(opts, :headers, []), conn, fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)
    end)
    |> then(fn conn ->
      if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn
    end)
    |> put_req_header("x-ixway-session-id", Keyword.get(opts, :session, session()))
    |> Gateway.call([])
  end

  defp session, do: "embed-#{System.unique_integer([:positive])}"

  defp settled(session_id) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_id)
  end

  defp header(headers, name), do: for({^name, value} <- headers, do: value)

  describe "routing and relay" do
    test "serves /v1/embeddings, the bare form and the doubled form", %{token: token} do
      for path <- ["/embeddings", "/v1/embeddings", "/v1/v1/embeddings"] do
        conn = embed(token, body(@model), path: path)
        assert conn.status == 200, "expected 200 for #{path}"
        assert conn.resp_body == OpenAIStubProvider.embeddings_json()
        assert_receive {:openai_stub_hit, "happy-embeddings", %{path: "/v1/embeddings"}}
      end
    end

    test "relays embeddings under the configured API prefix", %{token: token} do
      raw = body("text-embedding-prefixed")
      conn = embed(token, raw)
      assert conn.status == 200
      assert conn.resp_body == OpenAIStubProvider.embeddings_json()

      assert_receive {:openai_stub_hit, "happy-embeddings",
                      %{path: "/v1/openai/embeddings", body: ^raw}}
    end

    test "the upstream gets the client's exact bytes at /v1/embeddings with its own credential",
         %{token: token} do
      raw = body(@model)
      conn = embed(token, raw)

      assert conn.status == 200
      assert conn.resp_body == OpenAIStubProvider.embeddings_json()
      assert get_resp_header(conn, "x-ixway-request-id") != []

      assert_receive {:openai_stub_hit, "happy-embeddings", hit}
      assert hit.path == "/v1/embeddings"
      assert hit.body == raw
      assert header(hit.headers, "authorization") == ["Bearer " <> @upstream_key]

      # The Ixway key never reaches a provider, in any header.
      refute Enum.any?(hit.headers, fn {_name, value} -> String.contains?(value, token) end)
    end

    test "array input, base64 encoding and dimensions pass untouched", %{token: token} do
      raw =
        ~s({ "input" : ["first chunk", "second\\nchunk", [1, 2, 3]],"model":"#{@model}",) <>
          ~s( "encoding_format": "base64", "dimensions": 256, "user": "indexer" })

      assert embed(token, raw).status == 200
      assert_receive {:openai_stub_hit, "happy-embeddings", %{body: ^raw}}
    end

    test "a stream request is refused before dispatch", %{token: token} do
      conn = embed(token, ~s({"model": "#{@model}", "input": "x", "stream": true}))

      assert conn.status == 400

      assert %{"error" => %{"type" => "invalid_request_error", "message" => message}} =
               Jason.decode!(conn.resp_body)

      assert message =~ "does not stream"
      refute_receive {:openai_stub_hit, _, _}
    end
  end

  describe "refusals speak OpenAI's envelope" do
    test "an unauthenticated request is a 401 and reaches no upstream" do
      conn = embed(nil, body(@model))

      assert conn.status == 401

      assert %{"error" => %{"type" => "authentication_error", "param" => nil, "code" => nil}} =
               Jason.decode!(conn.resp_body)

      refute_receive {:openai_stub_hit, _, _}
    end

    test "a model no backend serves is a 404", %{token: token} do
      conn = embed(token, body("text-embedding-nowhere"))

      assert conn.status == 404
      decoded = Jason.decode!(conn.resp_body)
      assert %{"error" => %{"type" => "not_found_error"}} = decoded
      refute Map.has_key?(decoded, "type")
    end

    test "a model only a translating backend serves is refused, never translated", %{
      token: token
    } do
      conn = embed(token, body("claude-only-model"))

      assert conn.status == 404
      message = Jason.decode!(conn.resp_body)["error"]["message"]
      assert message =~ "/v1/embeddings is passthrough-only"
    end

    test "a backend whose path override names its chat endpoint is skipped", %{token: token} do
      conn = embed(token, body("text-embedding-custom-path"))

      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "passthrough-only"
      refute_receive {:openai_stub_hit, _, _}
    end
  end

  describe "failover and upstream errors" do
    test "a 429 from the first backend fails over before any byte is relayed", %{token: token} do
      session = session()
      conn = embed(token, body("text-embedding-failover"), session: session)

      assert conn.status == 200
      assert conn.resp_body == OpenAIStubProvider.embeddings_json()
      assert_receive {:openai_stub_hit, "error-429", %{path: "/v1/embeddings"}}
      assert_receive {:openai_stub_hit, "happy-embeddings", %{path: "/v1/embeddings"}}

      row = settled(session)
      assert row.backend_id == "embed-openai"
      assert row.status == "ok"
    end

    test "with nowhere left to go, the provider's error is relayed byte-exact", %{token: token} do
      session = session()
      conn = embed(token, body("text-embedding-limited"), session: session)

      assert conn.status == 429
      assert conn.resp_body == OpenAIStubProvider.error_429_json()

      row = settled(session)
      assert row.status == "upstream_error"
      assert row.usage == nil
      assert row.unpriced
    end
  end

  describe "settlement" do
    test "provider usage prices the input; output is zero, never invented", %{token: token} do
      session = session()
      assert embed(token, body(@model), session: session).status == 200

      row = settled(session)
      assert row.ingress_dialect == "openai_embeddings"
      assert row.egress_path == "passthrough"
      assert row.backend_id == "embed-openai"
      assert row.usage["input_tokens"] == 8
      assert row.usage["output_tokens"] == 0
      assert row.usage_json == %{"prompt_tokens" => 8, "total_tokens" => 8}
      refute row.unpriced
      # 8 tokens at $0.02 per million.
      assert Decimal.equal?(row.cost_usd, Decimal.new("0.00000016"))
    end

    test "a model with no price row is UNPRICED, not free", %{token: token} do
      session = session()
      assert embed(token, body(@unpriced_model), session: session).status == 200

      row = settled(session)
      assert row.usage["input_tokens"] == 8
      assert row.unpriced
      assert row.cost_usd == nil
    end

    test "a response without usage stays unknown", %{token: token} do
      session = session()
      assert embed(token, body("text-embedding-no-usage"), session: session).status == 200

      row = settled(session)
      assert row.usage == nil
      assert row.unpriced
      assert row.cost_usd == nil
    end
  end

  describe "observation" do
    test "the input is captured redacted, hashed as stored, and never walked", %{token: token} do
      session = session()
      leaked = "ixk_" <> String.duplicate("a1b2", 8)
      raw = body(@model, ["def handler(): pass", "token = #{leaked}"])

      assert embed(token, raw, session: session, headers: [{"x-ixway-agent-id", "indexer"}]).status ==
               200

      # The provider got the client's bytes; redaction is for what is kept.
      assert_receive {:openai_stub_hit, "happy-embeddings", %{body: ^raw}}

      row = settled(session)
      capture = Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^row.id)
      stored = CaptureBody.request_body(capture)

      refute stored =~ leaked
      assert stored =~ "[REDACTED]"
      assert stored =~ "def handler(): pass"
      assert capture.request_sha256 == :crypto.hash(:sha256, stored)

      # Known by route, ahead of the asserted agent, and outside every thread.
      assert row.first_block_hash == nil

      assert %{class: "utility", subclass: "embedding", method: "path", in_thread: false} =
               Repo.one!(
                 from r in "gateway_requests",
                   where: r.id == type(^row.id, :binary_id),
                   select: %{
                     class: r.request_class,
                     subclass: r.request_subclass,
                     method: r.class_method,
                     in_thread: r.in_thread
                   }
               )

      assert Repo.aggregate(
               from(b in "request_blocks",
                 where: b.gateway_request_id == type(^row.id, :binary_id)
               ),
               :count
             ) == 0
    end

    test "auxiliary utility analysis does not accrete an embeddings input", %{token: token} do
      previous = Application.get_env(:ixway, Extract)
      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)
      assert {:ok, _} = Settings.put("extract.include_utility", true)

      on_exit(fn ->
        Application.put_env(:ixway, Extract, previous || [])
        SettingsCache.delete("extract.include_utility")
      end)

      # A string `input` is exactly what a Responses body states a user turn
      # as, so read as a conversation it would mint one.
      session = session()

      assert embed(token, body(@model, "inspect the failing test"), session: session).status ==
               200

      row = settled(session)
      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})

      request = Accretion.load_for_accretion(row.id, body: :none)
      assert request.request_subclass == "embedding"
      assert request.derived_session_id
      assert request.accreted_at == nil
      assert Accretion.thread_rows(row.id) == []
    end
  end
end
