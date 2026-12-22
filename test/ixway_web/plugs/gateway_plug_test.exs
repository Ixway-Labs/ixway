defmodule IxwayWeb.Plugs.GatewayTest do
  # Global state everywhere: application env, the registry/key/budget/pricing
  # ETS tables, and the single chain writer. Shared-mode sandbox lets the
  # writer process persist inside this test's transaction.
  use Ixway.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ixway.Bench.StubProvider
  alias Ixway.Execution.{Audit, Correlation, Project, Queries, Span, Store, Trace}
  alias Ixway.Gateway.{Budget, Keys, ModelCatalog, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.{Derive, RawCapture, RequestRecord, Session, Sessions}
  alias Ixway.Pricing.Table
  alias IxwayWeb.Plugs.Gateway

  @past ~U[2026-01-01 00:00:00Z]

  setup do
    # Drain the ingest buffer before the sandbox owner stops (on_exit runs
    # LIFO, so this precedes DataCase's stop_owner) — otherwise envelopes
    # from this test persist inside the next test's transaction.
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp configure!(backends, aliases, baseline) do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: aliases,
      baseline: baseline,
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)
  end

  defp seed_prices!(model, input, output, cache_read) do
    {:ok, _n} =
      Table.put_rows([
        row(model, "input", input),
        row(model, "output", output),
        row(model, "cache_read", cache_read)
      ])

    :ok
  end

  defp row(pattern, usage_type, rate) do
    %{
      pattern: pattern,
      usage_type: usage_type,
      usd_per_million: rate,
      effective_from: @past,
      provenance: "catalog",
      source_ref: "test"
    }
  end

  defp create_key!(attrs \\ %{}) do
    {:ok, key, token} =
      Keys.create_key(Map.merge(%{name: "test-#{System.unique_integer([:positive])}"}, attrs))

    {key, token}
  end

  defp post_messages(token, body, headers \\ []) do
    conn =
      conn(:post, "/v1/messages?beta=true", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("anthropic-version", "2023-06-01")

    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> Gateway.call([])
  end

  defp chat_body(model, opts \\ []) do
    Jason.encode!(%{
      "model" => model,
      "max_tokens" => 64,
      "stream" => Keyword.get(opts, :stream, true),
      "messages" => [%{"role" => "user", "content" => "hi"}]
    })
  end

  defp settled_row do
    Observe.sync()
    Repo.one(from r in RequestRecord, order_by: [desc: r.chain_seq], limit: 1)
  end

  describe "streaming passthrough" do
    setup do
      stub = StubProvider.start(notify: self())

      configure!(
        [
          %{
            id: "stub",
            dialect: :anthropic,
            engine: :ollama,
            location: :cloud,
            base_url: stub,
            auth: :none,
            models: ["claude-hk-test-1", "claude-sn-test-1"],
            priority: 10
          }
        ],
        [],
        # The declared override (ADR-0270): the assertions below price against
        # this model, not the one each request asked for.
        %{model: "claude-sn-test-1", effective_from: @past, basis: :declared}
      )

      seed_prices!("claude-hk-test-1", "1", "5", "0.1")
      seed_prices!("claude-sn-test-1", "3", "15", "0.3")
      {key, token} = create_key!()
      %{key: key, token: token, stub: stub}
    end

    test "relays an Anthropic server tool byte for byte", %{token: token} do
      body = """
      { "model": "claude-hk-test-1", "max_tokens": 64, "stream": true,
        "messages": [{"role": "user", "content": "hi"}],
        "tools": [{"type": "web_search_20250305", "name": "web_search", "max_uses": 5}],
        "tool_choice": {"type": "tool", "name": "web_search"} }
      """

      assert post_messages(token, body).status == 200
      assert_receive {:stub_hit, _scenario, %{body: ^body}}
    end

    test "native Lemieux user-agent evidence reaches session derivation", %{token: token} do
      conn =
        post_messages(token, chat_body("claude-hk-test-1"), [
          {"user-agent", "Lemieux-Ixway/1"},
          {"x-ixway-session-id", "native-lemieux"}
        ])

      assert conn.status == 200
      row = settled_row()

      assert row.capture_provenance["harness_hint"] == %{
               "name" => "lemieux",
               "source" => "user_agent"
             }

      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})
      derived = Repo.get!(RequestRecord, row.id)
      session = Repo.get!(Session, derived.derived_session_id)
      assert session.harness == "lemieux"
      assert session.harness_source == "inferred"
    end

    test "client work context persists without raw capture and never changes key custody" do
      {key, token} = create_key!(%{raw_capture: false})

      conn =
        post_messages(token, chat_body("claude-hk-test-1"), [
          {"x-ixway-work-context",
           Jason.encode!(%{
             name: "Some other project",
             repository: "forge.example/other/notes",
             workspace: "/workspace"
           })}
        ])

      assert conn.status == 200
      assert_receive {:stub_hit, _scenario, %{headers: headers}}
      refute List.keymember?(headers, "x-ixway-work-context", 0)
      row = settled_row()
      assert row.project_id == key.project_id
      assert row.virtual_key_id == key.id
      assert row.capture_provenance["work_context"]["context"]["name"] == "Some other project"
      refute Repo.exists?(from c in RawCapture, where: c.gateway_request_id == ^row.id)
    end

    test "relays SSE byte-exact and settles usage, cost, and counterfactual", %{
      token: token,
      key: key
    } do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Ixway.Observe.tail_topic())

      conn =
        post_messages(token, chat_body("claude-hk-test-1"), [
          {"x-claude-code-session-id", "sess-abc-123"},
          {"x-ixway-application", "support-agent"},
          {"x-ixway-harness", "opencode"},
          {"x-ixway-work-context",
           Jason.encode!(%{
             name: "notes",
             repository: "forge.example/team/notes",
             workspace: "/workspace"
           })},
          {"x-ixway-environment", "test"},
          {"x-ixway-release", "v4"},
          {"x-ixway-workflow", "answer-ticket"},
          {"x-ixway-workflow-version", "4"},
          {"x-ixway-conversation-id", "ticket-42"},
          {"traceparent", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"},
          {"tracestate", "vendor=value"},
          {"x-ixway-telemetry-key", "ixt_test_capture_sentinel_26e8f"},
          {"cookie", "session_test_capture_sentinel_37f90"},
          {"anthropic-beta", "context-1m-2025-08-07"}
        ])

      assert conn.status == 200
      assert conn.resp_body == StubProvider.happy_sse()
      assert get_resp_header(conn, "x-ixway-session-id") == ["sess-abc-123"]
      assert [ixway_request_id] = get_resp_header(conn, "x-ixway-request-id")
      assert get_resp_header(conn, "request-id") == ["req_stub_123"]

      # The stub saw the anthropic-beta header (open-list forwarding) and the
      # forced identity encoding; the virtual key never left the house.
      assert_receive {:stub_hit, _scenario, %{headers: headers}}
      header_map = Map.new(headers)
      assert header_map["anthropic-beta"] == "context-1m-2025-08-07"
      assert header_map["accept-encoding"] == "identity"
      refute Map.has_key?(header_map, "x-api-key")
      refute Map.has_key?(header_map, "traceparent")
      refute Map.has_key?(header_map, "tracestate")
      refute Map.has_key?(header_map, "x-ixway-telemetry-key")
      refute Map.has_key?(header_map, "x-ixway-harness")
      refute Map.has_key?(header_map, "x-ixway-work-context")
      refute Map.has_key?(header_map, "cookie")

      row = settled_row()
      assert row.status == "ok"
      assert row.id == ixway_request_id
      assert row.project_id == key.project_id
      assert row.application_name == "support-agent"

      assert row.capture_provenance["work_context"] == %{
               "source" => "client_header",
               "context" => %{
                 "name" => "notes",
                 "repository" => "forge.example/team/notes",
                 "workspace" => "/workspace"
               }
             }

      assert row.capture_provenance["harness"] == %{
               "name" => "opencode",
               "source" => "client_header"
             }

      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})
      derived = Repo.get!(RequestRecord, row.id)
      session = Repo.get!(Session, derived.derived_session_id)
      assert session.harness == "opencode"
      assert session.harness_source == "client_reported"
      assert row.environment == "test"
      assert row.release == "v4"
      assert row.workflow_name == "answer-ticket"
      assert row.workflow_version == "4"
      assert row.conversation_id == "ticket-42"
      assert Base.encode16(row.trace_id, case: :lower) == "4bf92f3577b34da6a3ce929d0e0e4736"
      assert Base.encode16(row.caller_span_id, case: :lower) == "00f067aa0ba902b7"
      assert row.trace_flags == 1
      assert byte_size(row.tracestate_hash) == 32
      assert row.capture_provenance["traceparent"] == "client_header"
      assert row.stream == true
      assert row.backend_id == "stub"
      assert row.session_id == "sess-abc-123"
      assert row.session_source == "client_header"
      assert row.usage["input_tokens"] == 472
      # Last-wins: message_delta's cumulative 89, not message_start's 2.
      assert row.usage["output_tokens"] == 89
      assert row.usage["cache_read_tokens"] == 1800
      assert row.input_includes_cached == false
      assert Decimal.equal?(row.cost_usd, Decimal.new("0.001097"))
      assert row.unpriced == false
      assert row.baseline_model == "claude-sn-test-1"
      assert Decimal.equal?(row.baseline_cost_usd, Decimal.new("0.003291"))
      assert Decimal.equal?(row.saving_usd, Decimal.new("0.002194"))
      assert row.policy_source == "oss_default"
      assert byte_size(row.row_hash) == 32
      assert row.upstream_request_id == "req_stub_123"

      # App telemetry may arrive after the gateway row. The canonical request
      # id supersedes the earlier trace-context fallback rather than leaving
      # one billable request attached to two spans.
      project = Repo.get!(Project, key.project_id)
      caller_span = %{execution_span(row) | attributes: %{}}
      assert :ok = Store.persist_batch([%{project: project, spans: [caller_span]}])

      assert Repo.get_by!(Correlation,
               project_id: project.id,
               gateway_request_id: row.id,
               trace_id: row.trace_id,
               span_id: row.caller_span_id
             ).method == "trace_context"

      model_span = %{
        execution_span(row)
        | span_id: Base.decode16!("b7ad6b7169203331", case: :lower),
          parent_span_id: row.caller_span_id
      }

      assert :ok = Store.persist_batch([%{project: project, spans: [model_span]}])

      assert Repo.get_by!(Correlation,
               project_id: project.id,
               gateway_request_id: row.id,
               trace_id: row.trace_id,
               span_id: model_span.span_id
             ).method == "request_id"

      assert Repo.aggregate(
               from(c in Correlation,
                 where: c.project_id == ^project.id and c.gateway_request_id == ^row.id
               ),
               :count
             ) == 1

      # The inverse arrival order needs no request row at all: the correlation
      # is allowed to lead settlement, and fallback cannot overwrite it later.
      future_request_id = Ecto.UUID.generate()
      future_trace_id = :crypto.strong_rand_bytes(16)

      future_span = %{
        model_span
        | trace_id: future_trace_id,
          span_id: :crypto.strong_rand_bytes(8),
          parent_span_id: :crypto.strong_rand_bytes(8),
          attributes: %{"ixway.request.id" => future_request_id}
      }

      assert :ok = Store.persist_batch([%{project: project, spans: [future_span]}])

      assert Repo.get_by!(Correlation, gateway_request_id: future_request_id).method ==
               "request_id"

      assert :ok =
               Store.correlate_gateway_row(%{
                 id: future_request_id,
                 project_id: project.id,
                 trace_id: future_trace_id,
                 caller_span_id: future_span.parent_span_id
               })

      assert Repo.get_by!(Correlation, gateway_request_id: future_request_id).span_id ==
               future_span.span_id

      [application] = Queries.applications(project.id)
      assert Decimal.equal?(application.cost_usd, row.cost_usd)
      assert application.unpriced_requests == 0

      run =
        Enum.find(
          Queries.runs(project.id, application.app.id),
          &(&1.trace.trace_id == row.trace_id)
        )

      assert run.requests == 1
      assert Decimal.equal?(run.cost_usd, row.cost_usd)

      capture = Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^row.id)
      assert capture.response_body == StubProvider.happy_sse()
      assert capture.path == "/v1/messages?beta=true"
      assert capture.chunk_timings != []
      assert String.starts_with?(capture.request_headers["x-api-key"], "<fp:")
      assert String.starts_with?(capture.request_headers["x-ixway-telemetry-key"], "<fp:")
      assert String.starts_with?(capture.request_headers["cookie"], "<fp:")
      refute inspect(capture.request_headers) =~ "ixt_test_capture_sentinel_26e8f"
      refute inspect(capture.request_headers) =~ "session_test_capture_sentinel_37f90"

      assert_receive {:gateway_request, %{status: "ok", unpriced: false}}
    end

    test "the explicit Ixway session header outranks CLI-inferred session headers", %{
      token: token
    } do
      conn =
        post_messages(token, chat_body("claude-hk-test-1"), [
          {"x-claude-code-session-id", "claude-session"},
          {"x-ixway-session-id", "conductor-session"},
          {"thread-id", "codex-thread"}
        ])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-session-id") == ["conductor-session"]

      row = settled_row()
      assert row.session_id == "conductor-session"
      assert row.session_source == "client_header"
    end

    test "a gateway-only Lemieux TUI request remains fully observable without OTLP", %{
      token: token,
      key: key
    } do
      conn =
        post_messages(token, chat_body("claude-hk-test-1"), [
          {"x-claude-code-session-id", "lmx-gateway-only-session"},
          {"x-ixway-application", "lemieux-tui"},
          {"x-ixway-conversation-id", "lmx-conversation"}
        ])

      assert conn.status == 200
      assert_receive {:stub_hit, _scenario, %{headers: headers}}
      refute Map.has_key?(Map.new(headers), "traceparent")

      row = settled_row()
      assert row.project_id == key.project_id
      assert row.application_name == "lemieux-tui"
      assert row.conversation_id == "lmx-conversation"
      assert row.session_id == "lmx-gateway-only-session"
      assert row.requested_model == "claude-hk-test-1"
      assert row.resolved_model == "claude-hk-test-1"
      assert row.backend_id == "stub"
      assert row.status == "ok"
      assert row.usage["input_tokens"] == 472
      assert row.usage["cache_read_tokens"] == 1800
      assert Decimal.equal?(row.cost_usd, Decimal.new("0.001097"))
      assert row.routing_decision["selected"]["backend"] == "stub"
      # Struct ordering compares microseconds before seconds. A response that
      # crosses a second boundary must still follow its dispatch chronologically.
      assert DateTime.compare(row.first_byte_at, row.upstream_started_at) in [:eq, :gt]
      assert is_nil(row.trace_id)
      assert is_nil(row.caller_span_id)

      assert Repo.aggregate(Trace, :count) == 0
      assert Repo.aggregate(Span, :count) == 0
      assert Repo.aggregate(Correlation, :count) == 0
      refute Enum.any?(Audit.findings(), &String.contains?(&1, "missing OTLP"))

      assert Enum.any?(
               Sessions.overview(),
               &(&1.asserted_key == "lmx-gateway-only-session" and &1.requests == 1)
             )
    end

    test "preserves trace context only for an explicitly trusted backend", %{
      token: token,
      stub: stub
    } do
      configure!(
        [
          %{
            id: "trusted-stub",
            dialect: :anthropic,
            base_url: stub,
            auth: :none,
            models: ["trusted-model"],
            trace_context: :preserve
          }
        ],
        [],
        nil
      )

      traceparent = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

      assert post_messages(token, chat_body("trusted-model"), [{"traceparent", traceparent}]).status ==
               200

      assert_receive {:stub_hit, _scenario, %{headers: headers}}
      assert Map.new(headers)["traceparent"] == traceparent
    end

    test "a backend's forwarding pins and denies client headers and query", %{
      token: token,
      stub: stub
    } do
      configure!(
        [
          %{
            id: "open-stub",
            dialect: :anthropic,
            base_url: stub,
            auth: :none,
            models: ["open-model"]
          },
          %{
            id: "guarded-stub",
            dialect: :anthropic,
            base_url: stub,
            auth: :none,
            models: ["guarded-model"],
            forwarding: %{
              pin_headers: %{"OpenAI-Organization" => "org-operator"},
              deny_headers: ["openai-project", "cf-aig-*"],
              deny_query: ["*"]
            }
          }
        ],
        [],
        nil
      )

      client = [
        {"openai-organization", "org-client"},
        {"openai-project", "proj-client"},
        {"cf-aig-cache-ttl", "60"},
        {"x-client-flag", "kept"}
      ]

      # The default is unchanged: everything the client sent goes up.
      assert post_messages(token, chat_body("open-model"), client).status == 200
      assert_receive {:stub_hit, _scenario, %{headers: headers, query: "beta=true"}}
      headers = Map.new(headers)
      assert headers["openai-organization"] == "org-client"
      assert headers["openai-project"] == "proj-client"
      assert headers["cf-aig-cache-ttl"] == "60"

      assert post_messages(token, chat_body("guarded-model"), client).status == 200
      assert_receive {:stub_hit, _scenario, %{headers: guarded, query: ""}}

      assert Enum.filter(guarded, &(elem(&1, 0) == "openai-organization")) ==
               [{"openai-organization", "org-operator"}]

      guarded = Map.new(guarded)
      refute Map.has_key?(guarded, "openai-project")
      refute Map.has_key?(guarded, "cf-aig-cache-ttl")
      assert guarded["x-client-flag"] == "kept"
    end

    test "mid-stream upstream error relays in-band and records structured failure", %{
      token: token
    } do
      conn =
        post_messages(token, chat_body("claude-hk-test-1"), [
          {"x-stub-scenario", "mid-stream-error"}
        ])

      assert conn.status == 200
      assert conn.resp_body == StubProvider.mid_stream_error()

      row = settled_row()
      assert row.status == "upstream_error"
      assert row.http_status == 200
      assert row.interrupted == true
      assert row.usage["input_tokens"] == 472
      assert row.upstream_request_id == "req_stub_stream_error"

      assert row.error == %{
               "event" => "error",
               "message" => "Overloaded",
               "request_id" => "req_stub_stream_error",
               "source" => "upstream_sse",
               "type" => "overloaded_error"
             }
    end

    test "a terminal SSE error never retries after the first response byte", %{token: token} do
      failing = StubProvider.start(always: "mid-stream-error")
      healthy = StubProvider.start(notify: self())

      configure!(
        [
          %{
            id: "partial",
            provider: :anthropic,
            dialect: :anthropic,
            base_url: failing,
            auth: :none,
            models: ["partial-error-model"],
            priority: 10
          },
          %{
            id: "unused-fallback",
            provider: :anthropic,
            dialect: :anthropic,
            base_url: healthy,
            auth: :none,
            models: ["partial-error-model"],
            priority: 20
          }
        ],
        [],
        nil
      )

      conn = post_messages(token, chat_body("partial-error-model"))

      assert conn.status == 200
      assert conn.resp_body == StubProvider.mid_stream_error()
      refute_receive {:stub_hit, _scenario, _request}, 50

      row = settled_row()
      assert row.status == "upstream_error"
      assert row.backend_id == "partial"
      assert row.interrupted
      assert row.usage["input_tokens"] == 472
      assert row.usage["output_tokens"] == nil
      refute row.usage["usage_complete"]
      assert row.usage_json["output_tokens"] == 1
      assert row.unpriced
      assert row.cost_usd == nil
      assert row.error["provider"] == "anthropic"
      assert row.error["source"] == "upstream_sse"
      assert length(row.routing_decision["attempts"]) == 1
    end

    test "generated session when nothing asserted", %{token: token} do
      conn = post_messages(token, chat_body("claude-hk-test-1"))
      [session_id] = get_resp_header(conn, "x-ixway-session-id")
      assert {:ok, _} = Ecto.UUID.cast(session_id)

      row = settled_row()
      assert row.session_id == session_id
      assert row.session_source == "generated"
    end

    test "metadata.user_id asserts identity when no header does", %{token: token} do
      # Claude Code asserts identity in `metadata.user_id` as a secondary
      # assertion, sent as a JSON *object*; the extractor only matched an older
      # underscore-joined form, so it returned nil for those requests. A client
      # that also sends the header masks the gap, which leaves the fallback
      # dead precisely for the clients that need one.
      body =
        "claude-hk-test-1"
        |> chat_body()
        |> Jason.decode!()
        |> Map.put("metadata", %{
          "user_id" =>
            Jason.encode!(%{
              "account_uuid" => "00000000-0000-4000-8000-00000000acc1",
              "device_id" => "synthetic0device0id00000000000000001",
              "session_id" => "00000000-0000-4000-8000-000000005e55"
            })
        })
        |> Jason.encode!()

      conn = post_messages(token, body)

      assert get_resp_header(conn, "x-ixway-session-id") ==
               ["00000000-0000-4000-8000-000000005e55"]

      row = settled_row()
      assert row.session_id == "00000000-0000-4000-8000-000000005e55"
      assert row.session_source == "metadata"
    end

    test "a client-controlled session header is bounded at the plug", %{token: token} do
      # Client-asserted identity is unbounded on the wire. Bounding it is what
      # keeps an oversized header from becoming a served-but-unrecorded
      # request — i.e. a budget bypass — and the only test that named this
      # built an Envelope by hand and never ran the plug at all, so deleting
      # the bound would have left it green.
      long_id = String.duplicate("z", 4000)

      conn =
        post_messages(token, chat_body("claude-hk-test-1"), [
          {"x-claude-code-session-id", long_id}
        ])

      assert conn.status == 200

      row = settled_row()
      assert byte_size(row.session_id) == 255
      assert row.session_id == String.slice(long_id, 0, 255)
    end

    test "the legacy underscore-joined user_id still asserts", %{token: token} do
      body =
        "claude-hk-test-1"
        |> chat_body()
        |> Jason.decode!()
        |> Map.put("metadata", %{
          "user_id" => "user_abc_account__session_00000000-0000-4000-8000-000000005e55"
        })
        |> Jason.encode!()

      conn = post_messages(token, body)

      assert get_resp_header(conn, "x-ixway-session-id") ==
               ["00000000-0000-4000-8000-000000005e55"]
    end
  end

  defp execution_span(row) do
    %{
      trace_id: row.trace_id,
      span_id: row.caller_span_id,
      parent_span_id: nil,
      name: "model-call",
      kind: "model",
      otel_kind: 3,
      started_at: row.requested_at,
      ended_at: row.completed_at,
      status_code: 1,
      status_message: nil,
      attributes: %{"ixway.request.id" => row.id},
      resource: %{"service.name" => "support-agent"},
      application_name: "support-agent",
      service_namespace: "",
      environment: "test",
      release: "v4",
      workflow_name: "answer-ticket",
      workflow_version: "4",
      conversation_id: "ticket-42",
      scope_name: "gateway-test",
      scope_version: "1",
      schema_url: nil,
      links: [],
      dropped_attributes_count: 0,
      flags: 1,
      sampled: true,
      source: "sdk",
      observed_at: DateTime.utc_now()
    }
  end

  describe "error passthrough and failover" do
    test "pre-stream 400 relays byte-exact (load-bearing wording intact)" do
      stub = StubProvider.start(notify: self())

      configure!(
        [
          %{
            id: "stub",
            dialect: :anthropic,
            engine: :ollama,
            base_url: stub,
            auth: :none,
            models: ["claude-err-test-1"],
            priority: 10
          }
        ],
        [],
        nil
      )

      {_key, token} = create_key!()

      conn =
        post_messages(token, chat_body("claude-err-test-1"), [{"x-stub-scenario", "error-400"}])

      assert conn.status == 400
      assert conn.resp_body == StubProvider.error_400()
      assert conn.resp_body =~ "prompt is too long"

      row = settled_row()
      assert row.status == "upstream_error"
      assert row.http_status == 400
      assert row.unpriced == true
      assert is_nil(row.usage)
    end

    test "529 fails over to the next candidate and cools the first down" do
      failing = StubProvider.start(always: "error-529")
      healthy = StubProvider.start(notify: self())

      configure!(
        [
          %{
            id: "b1",
            dialect: :anthropic,
            engine: :ollama,
            base_url: failing,
            auth: :none,
            models: ["failover-model"],
            priority: 10
          },
          %{
            id: "b2",
            dialect: :anthropic,
            engine: :ollama,
            base_url: healthy,
            auth: :none,
            models: ["failover-model"],
            priority: 20
          }
        ],
        [],
        nil
      )

      {_key, token} = create_key!()
      conn = post_messages(token, chat_body("failover-model"))

      assert conn.status == 200
      assert conn.resp_body == StubProvider.happy_sse()
      assert Registry.cooled_down?("b1")
      refute Registry.cooled_down?("b2")

      row = settled_row()
      assert row.backend_id == "b2"
      attempts = row.routing_decision["attempts"]

      assert [
               %{"outcome" => %{"kind" => "upstream_error", "http_status" => 529}},
               %{"outcome" => %{"kind" => "relayed"}}
             ] = attempts
    end

    test "a relayed saturation error keeps attribution and serializes structurally" do
      # Ollama's queue-overflow body is its only saturation signal. When the
      # saturated answer is the final relay, the settled row must still name
      # the backend — it *is* this backend's answer — and the outcome must be
      # data, not an inspect-string through the catchall.
      busy = StubProvider.start(always: "ollama-busy")

      configure!(
        [
          %{
            id: "busy",
            dialect: :anthropic,
            engine: :ollama,
            base_url: busy,
            auth: :none,
            models: ["busy-model"],
            priority: 10
          }
        ],
        [],
        nil
      )

      {_key, token} = create_key!()
      conn = post_messages(token, chat_body("busy-model"))

      assert conn.status == 503

      row = settled_row()
      assert row.backend_id == "busy"
      assert row.resolved_model == "busy-model"

      assert [%{"outcome" => %{"kind" => "saturated", "http_status" => 503}}] =
               row.routing_decision["attempts"]
    end

    test "exhausted candidates relay the last upstream error byte-exact" do
      failing = StubProvider.start(always: "error-529")

      configure!(
        [
          %{
            id: "only",
            dialect: :anthropic,
            engine: :ollama,
            base_url: failing,
            auth: :none,
            models: ["failover-model"],
            priority: 10
          }
        ],
        [],
        nil
      )

      {_key, token} = create_key!()
      conn = post_messages(token, chat_body("failover-model"))

      assert conn.status == 529
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "overloaded_error"
    end
  end

  describe "model rewrite fidelity" do
    setup do
      stub = StubProvider.start(always: "echo")

      configure!(
        [
          %{
            id: "echo",
            dialect: :anthropic,
            engine: :ollama,
            base_url: stub,
            auth: :none,
            models: ["qwen-echo-test", "claude-echo-direct"],
            priority: 10
          }
        ],
        [
          %{
            name: "claude-echo-alias",
            targets: [%{backend: "echo", model: "qwen-echo-test"}]
          }
        ],
        nil
      )

      {_key, token} = create_key!()
      %{token: token}
    end

    test "alias rewrite splices only the model value", %{token: token} do
      prefix = ~s({"model":)

      suffix =
        ~s(,  "max_tokens":10,\n"messages":[{"role":"user","content":"hi"}],) <>
          ~s("temperature":0.10,"unknown":{"model":"decoy"},"stream":false})

      raw = prefix <> ~s("claude-echo-alias") <> suffix
      expected = prefix <> ~s("qwen-echo-test") <> suffix

      conn = post_messages(token, raw)
      assert conn.status == 200

      echoed = Jason.decode!(conn.resp_body)
      assert Base.decode64!(echoed["received_body"]) == expected
      assert echoed["query"] == "beta=true"
    end

    test "dialect-matched explicit model relays the body byte-identical", %{token: token} do
      raw =
        ~s({"model":"claude-echo-direct","max_tokens": 7,"stream":false,) <>
          ~s("system":[{"type":"text","text":"attribution"},{"type":"text","text":"real"}],) <>
          ~s("messages":[{"role":"user","content":"hi"}],"cache_control_junk":0.500})

      conn = post_messages(token, raw)
      echoed = Jason.decode!(conn.resp_body)
      assert Base.decode64!(echoed["received_body"]) == raw
    end
  end

  describe "auth and budget" do
    setup do
      stub = StubProvider.start()

      configure!(
        [
          %{
            id: "stub",
            dialect: :anthropic,
            engine: :ollama,
            base_url: stub,
            auth: :none,
            models: ["claude-auth-test"],
            priority: 10
          }
        ],
        [],
        nil
      )

      :ok
    end

    test "rejects a missing or bogus key with a dialect envelope" do
      conn =
        conn(:post, "/v1/messages", chat_body("claude-auth-test"))
        |> put_req_header("content-type", "application/json")
        |> Gateway.call([])

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "authentication_error"

      conn =
        conn(:post, "/v1/messages", chat_body("claude-auth-test"))
        |> put_req_header("x-api-key", "ixk_bogus")
        |> Gateway.call([])

      assert conn.status == 401
    end

    test "accepts the key via bearer under any scheme casing and via x-ixway-key" do
      {_key, token} = create_key!()

      for header <- [
            {"authorization", "Bearer " <> token},
            {"authorization", "bearer " <> token},
            {"authorization", "BEARER " <> token},
            {"x-ixway-key", token}
          ] do
        conn =
          conn(:post, "/v1/messages", chat_body("claude-auth-test", stream: false))
          |> put_req_header("content-type", "application/json")
          |> put_req_header(elem(header, 0), elem(header, 1))
          |> Gateway.call([])

        assert conn.status == 200
      end
    end

    test "budget exhaustion is a 429 the SDKs are told not to retry" do
      {key, token} = create_key!(%{budget_usd: "0.001", budget_window: "daily"})
      window = Budget.window_key("daily", DateTime.utc_now())
      Budget.record_spend(key.id, window, 2_000)

      conn = post_messages(token, chat_body("claude-auth-test"))
      assert conn.status == 429
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "rate_limit_error"
      assert get_resp_header(conn, "x-should-retry") == ["false"]
      assert [_reset] = get_resp_header(conn, "x-ixway-budget-reset")
    end

    test "unknown model is a 404 not_found_error" do
      {_key, token} = create_key!()
      conn = post_messages(token, chat_body("no-such-model"))
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "not_found_error"
    end

    test "an asserted user changes no key or budget resolution (ADR-0065 D2)" do
      # A client may say who is behind a request; the gateway records the
      # claim beside the key and reads it for nothing else. The key still
      # authenticates, the key's budget still refuses, and no counter is ever
      # kept under the asserted name — a bogus `x-ixway-user` can neither
      # borrow nor escape a budget.
      {key, token} = create_key!(%{budget_usd: "0.001", budget_window: "daily"})
      window = Budget.window_key("daily", DateTime.utc_now())

      conn =
        post_messages(token, chat_body("claude-auth-test", stream: false), [
          {"x-ixway-user", "someone-else"}
        ])

      assert conn.status == 200

      row = settled_row()
      assert row.virtual_key_id == key.id
      assert row.asserted_user == "someone-else"
      assert row.asserted_user_source == "header"

      Budget.record_spend(key.id, window, 2_000)

      for user <- ["someone-else", "a-brand-new-user"] do
        conn = post_messages(token, chat_body("claude-auth-test"), [{"x-ixway-user", user}])
        assert conn.status == 429, "asserting #{user} must not escape the key's budget"
      end

      assert Budget.spent_micro("someone-else", window) == 0
      assert Budget.spent_micro("a-brand-new-user", window) == 0
    end
  end

  describe "path normalization and models listing" do
    setup do
      stub = StubProvider.start()

      configure!(
        [
          %{
            id: "stub",
            dialect: :anthropic,
            engine: :ollama,
            base_url: stub,
            auth: :none,
            models: ["claude-path-test"],
            supports_count_tokens: false,
            priority: 10
          }
        ],
        [
          %{
            name: "claude-path-alias",
            display_name: "ixway alias",
            targets: [%{backend: "stub", model: "claude-path-test"}]
          }
        ],
        nil
      )

      {_key, token} = create_key!()
      %{token: token}
    end

    test "serves bare and doubled /v1 paths", %{token: token} do
      for path <- ["/messages", "/v1/messages", "/v1/v1/messages"] do
        conn =
          conn(:post, path, chat_body("claude-path-test", stream: false))
          |> put_req_header("content-type", "application/json")
          |> put_req_header("x-api-key", token)
          |> Gateway.call([])

        assert conn.status == 200, "expected 200 for #{path}"
      end
    end

    test "GET /v1/models lists aliases and concrete models, authenticated", %{token: token} do
      conn =
        conn(:get, "/v1/models")
        |> put_req_header("x-api-key", token)
        |> Gateway.call([])

      assert conn.status == 200
      %{"object" => "list", "data" => data} = Jason.decode!(conn.resp_body)
      ids = Enum.map(data, & &1["id"])
      assert ids == Enum.map(ModelCatalog.entries(), & &1["id"])
      assert "claude-path-alias" in ids
      assert "claude-path-test" in ids
      refute Enum.any?(ids, &String.contains?(&1, "*"))

      entries = Map.new(data, &{&1["id"], &1})
      dialects = ["anthropic", "openai_chat", "responses", "gemini"]
      assert entries["claude-path-alias"]["ixway_ingress_dialects"] == dialects
      assert entries["claude-path-test"]["ixway_ingress_dialects"] == dialects
      assert entries["claude-path-alias"]["ixway_model_kind"] == "alias"
      assert entries["claude-path-test"]["ixway_model_kind"] == "concrete"
      assert entries["claude-path-alias"]["ixway_recommended"] == false
      assert entries["claude-path-alias"]["ixway_default_for"] == []

      assert entries["claude-path-alias"]["ixway_resilience"] == %{
               "mid_stream_failover" => false,
               "pre_first_byte_failover_possible" => false
             }

      assert get_in(entries, ["claude-path-test", "ixway_capabilities", "tools", "status"]) in ~w(supported unsupported partial unknown)

      conn = conn(:get, "/v1/models") |> Gateway.call([])
      assert conn.status == 401
    end

    test "GET /v1/models keeps a provider-less wildcard-only topology empty", %{token: token} do
      # A backend with no provider catalogue to follow and no declared IDs
      # serves nothing, so it publishes nothing — and since ADR-0111 those are
      # the same statement rather than the old asymmetry, where a pattern
      # routed but never appeared here.
      configure!(
        [
          %{
            id: "undeclared",
            dialect: :anthropic,
            base_url: "https://api.anthropic.com",
            auth: :client_passthrough,
            models: []
          }
        ],
        [],
        nil
      )

      conn =
        conn(:get, "/v1/models")
        |> put_req_header("x-api-key", token)
        |> Gateway.call([])

      assert conn.status == 200
      assert %{"data" => [], "object" => "list"} = Jason.decode!(conn.resp_body)
    end

    test "count_tokens with no capable backend is a 404", %{token: token} do
      conn =
        conn(:post, "/v1/messages/count_tokens", chat_body("claude-path-test", stream: false))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-api-key", token)
        |> Gateway.call([])

      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "not_found_error"
    end

    test "non-gateway paths fall through untouched", %{token: token} do
      conn =
        conn(:get, "/users/log-in")
        |> put_req_header("x-api-key", token)
        |> Gateway.call([])

      refute conn.halted
      assert conn.state == :unset
    end

    test "an unrecognized /v1 path is a JSON 404, never HTML", %{token: token} do
      # Never return HTML. A client pointed at the gateway with
      # ANTHROPIC_BASE_URL parses every response as JSON, so falling through
      # to Phoenix's HTML error page surfaces as `JSON Parse error:
      # Unrecognized token '<'` — the failure is reported at the parse, with
      # the real cause (a path this gateway does not serve) nowhere in sight.
      for {method, path} <- [
            {:post, "/v1/complete"},
            {:post, "/v1/oauth/token"},
            {:get, "/v1/messages"},
            {:post, "/messages/count_tokens/extra"}
          ] do
        conn =
          conn(method, path, "")
          |> put_req_header("x-api-key", token)
          |> Gateway.call([])

        assert conn.halted, "expected the gateway to claim #{method} #{path}"
        assert conn.status == 404
        assert [content_type] = get_resp_header(conn, "content-type")
        assert content_type =~ "application/json"
        refute conn.resp_body =~ "<!DOCTYPE html>"
        assert Jason.decode!(conn.resp_body)["error"]["type"] == "not_found_error"
      end
    end

    test "an unrecognized /v1 path 404s without a valid key" do
      # The path is absent regardless of who asks; answering 401 here would
      # send a client into an auth loop over a route that does not exist.
      conn = conn(:post, "/v1/complete", "") |> Gateway.call([])

      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "not_found_error"
    end

    test "app routes outside the API surface still reach the router" do
      for path <- ["/", "/tail", "/tidewave/mcp", "/dev/dashboard"] do
        conn = conn(:get, path) |> Gateway.call([])

        refute conn.halted, "expected #{path} to fall through to the router"
        assert conn.state == :unset
      end
    end

    test "the canonical reserved /v1/ixway prefix falls through to the router" do
      for path <- [
            "/v1/ixway/feedback",
            "/v1/ixway",
            "/v1/ixway/anything-else"
          ] do
        conn = conn(:post, path, "") |> Gateway.call([])

        refute conn.halted, "expected #{path} to fall through to the router"
        assert conn.state == :unset
      end
    end

    test "noncanonical reserved-prefix spellings stay on the gateway's JSON surface" do
      for path <- [
            "/V1/ixway/feedback",
            "//v1/ixway/feedback",
            "/v1/v1/ixway/feedback"
          ] do
        conn = conn(:post, path, "") |> Gateway.call([])

        assert conn.halted, "expected the gateway to claim #{path}"
        assert conn.status == 404
        assert Jason.decode!(conn.resp_body)["error"]["type"] == "not_found_error"
      end
    end

    test "the carve-out is one prefix, not a hole in the claim" do
      for path <- ["/v1/ixwayish", "/v1/ixway-feedback", "/v1/not-ixway"] do
        conn = conn(:post, path, "") |> Gateway.call([])

        assert conn.halted, "expected the gateway to claim #{path}"
        assert conn.status == 404
        assert Jason.decode!(conn.resp_body)["error"]["type"] == "not_found_error"
      end
    end
  end
end
