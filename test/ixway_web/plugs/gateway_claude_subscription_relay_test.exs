defmodule IxwayWeb.Plugs.GatewayClaudeSubscriptionRelayTest do
  use Ixway.DataCase, async: false
  require Logger

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias Ixway.Accounts.{DataExport, Scope}
  alias Ixway.AccountsFixtures
  alias Ixway.Bench.StubProvider
  alias Ixway.Egress.ClaudeSubscriptionTransport
  alias Ixway.Gateway.{ClaudeSubscriptionRelay, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.{CaptureBody, RawCapture, RequestRecord}
  alias Ixway.Operator.{Setting, SettingsCache}
  alias Ixway.Security.ClaudeSubscriptionCredential
  alias Ixway.SharedRuntime.TestTLS
  alias IxwayWeb.{Endpoint, MetricsHistory, Telemetry}

  @bearer "Bearer sk-ant-oat01-synthetic-native-subscription"
  @model "claude-sonnet-4-6"
  @alternative "claude-haiku-4-5"
  @path "/claude-subscription/v1/messages"
  @body ~s({ "model" : "claude-sonnet-4-6", "max_tokens": 8, "messages": [] })

  defmodule FixtureTCP do
    @moduledoc false

    def getaddrs(~c"api.anthropic.com", _timer), do: {:ok, [{127, 0, 0, 1}]}
    def getaddrs(_host, _timer), do: {:error, :nxdomain}
    defdelegate getserv(port), to: :inet_tcp

    def connect({127, 0, 0, 1}, 443, opts, timeout),
      do: :inet_tcp.connect({127, 0, 0, 1}, :persistent_term.get(__MODULE__), opts, timeout)

    defdelegate connect(host, port, opts, timeout), to: :inet_tcp
  end

  defmodule FixtureAnthropic do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, %{owner: owner, fallback_url: fallback_url}) do
      {:ok, body, conn} = read_body(conn)

      send(
        owner,
        {:anthropic_wire, conn.host, conn.request_path, conn.query_string, conn.req_headers, body}
      )

      port = get_peer_data(conn).port
      send(owner, {:anthropic_connection, port})

      if get_req_header(conn, "anthropic-beta") == ["hold"] do
        send(owner, {:anthropic_holding, self()})

        receive do
          :release -> :ok
        after
          5_000 -> raise "test did not release the fixture request"
        end
      end

      status =
        case get_req_header(conn, "anthropic-beta") do
          ["redirect"] -> 307
          ["exhausted"] -> 429
          ["missing-model"] -> 404
          ["server-error"] -> 529
          _ -> 200
        end

      fixture = {status, conn.request_path, get_req_header(conn, "anthropic-beta")}

      conn =
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("request-id", "req_synthetic_anthropic")

      respond(conn, fixture, fallback_url)
    end

    defp respond(conn, {200, "/v1/messages/count_tokens", _}, _url) do
      send_resp(conn, 200, ~s({ "input_tokens": 14 }))
    end

    defp respond(conn, {200, "/v1/messages", ["stream"]}, _url) do
      conn
      |> put_resp_content_type("text/event-stream")
      |> send_resp(200, """
      event: message_start
      data: {"type":"message_start","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":3,"cache_read_input_tokens":11}}}

      event: message_delta
      data: {"type":"message_delta","usage":{"output_tokens":7}}

      event: message_stop
      data: {"type":"message_stop"}

      """)
    end

    defp respond(conn, {200, "/v1/messages", ["connection-fixture"]}, _url) do
      conn =
        conn
        |> put_resp_header("connection", " X-Fixture-Hop , ReTrY-AfTeR ")
        |> prepend_resp_headers([{"connection", "AnThRoPiC-FiXtUrE-HoP"}])
        |> put_resp_header("x-fixture-hop", "first hop")
        |> put_resp_header("anthropic-fixture-hop", "other hop")
        |> put_resp_header("retry-after", "90")
        |> put_resp_header("anthropic-fixture-end", "end to end")

      send_resp(conn, 200, ~s({ "content": [] }))
    end

    defp respond(conn, {200, _, _}, _url) do
      send_resp(
        conn,
        200,
        ~s({ "model": "claude-sonnet-4-6", "usage": {"input_tokens": 3, "output_tokens": 7, "cache_read_input_tokens": 11}, "content": [] })
      )
    end

    defp respond(conn, {307, _, _}, url) do
      conn
      |> put_resp_header("location", url <> "/v1/messages")
      |> send_resp(307, ~s({ "message": "redirect" }))
    end

    defp respond(conn, {429, _, _}, _url) do
      conn
      |> put_resp_header("retry-after", "45")
      |> put_resp_header("anthropic-ratelimit-unified-status", "rejected")
      |> send_resp(
        429,
        ~s({ "type": "error", "error": {"type": "rate_limit_error", "message": "plan exhausted"} })
      )
    end

    defp respond(conn, {404, _, _}, _url),
      do: send_resp(conn, 404, ~s({ "message": "no such model" }))

    defp respond(conn, {529, _, _}, _url) do
      ["Bearer " <> token] = get_req_header(conn, "authorization")

      conn
      |> put_resp_header("request-id", token)
      |> put_resp_header("x-fixture-echo", token)
      |> send_resp(529, Jason.encode!(%{error: %{message: "failed for " <> token}}))
    end
  end

  @tag :tmp_dir
  test "relays one request to the TLS-pinned origin and captures only subscription usage by default",
       %{tmp_dir: dir} do
    %{key: key, token: token} = configure(dir)

    response = relay(token)
    assert response.status == 200
    assert response.resp_body =~ ~s("cache_read_input_tokens": 11)
    assert get_resp_header(response, "x-ixway-resolved-model") == [@model]
    assert get_resp_header(response, "x-ixway-resolution-reason") == ["claude_subscription_relay"]
    assert ClaudeSubscriptionCredential.redact(@bearer) == @bearer

    assert_receive {:anthropic_wire, "api.anthropic.com", "/v1/messages", "beta=true", headers,
                    @body}

    assert values(headers, "anthropic-version") == ["2023-06-01"]
    assert values(headers, "anthropic-beta") == ["oauth-2025-04-20, prompt-caching-2024-07-31"]
    assert values(headers, "authorization") == [@bearer]
    assert values(headers, "x-ixway-key") == []
    assert values(headers, "x-api-key") == []
    assert values(headers, "traceparent") == []

    row = settled(response)
    assert row.virtual_key_id == key.id
    assert row.requested_model == @model
    assert row.resolved_model == @model
    assert row.served_model == @model
    assert row.usage["input_tokens"] == 3
    assert row.usage["output_tokens"] == 7
    assert row.usage["cache_read_tokens"] == 11
    assert row.upstream_started_at
    assert row.first_byte_at
    assert row.completed_at
    assert row.cost_basis == "subscription_unallocated"
    assert is_nil(row.cost_usd)
    assert row.upstream_credential_fp == Observe.credential_fingerprint(@bearer)
    assert row.routing_decision["feature_values"]["passthrough_plan"] == "claude"
    refute Repo.get_by(RawCapture, gateway_request_id: row.id)
  end

  @tag :tmp_dir
  test "relays a native SSE stream and native count-tokens through the same origin", %{
    tmp_dir: dir
  } do
    %{token: token} = configure(dir)
    body = String.replace(@body, ~s("messages"), ~s("stream": true, "messages"))

    stream = relay(token, body: body, beta: "stream")
    assert stream.status == 200
    assert get_resp_header(stream, "content-type") == ["text/event-stream; charset=utf-8"]
    assert stream.resp_body =~ "event: message_stop\n"
    assert_receive {:anthropic_wire, "api.anthropic.com", "/v1/messages", _, _, ^body}
    row = settled(stream)
    assert row.status == "ok"
    assert row.served_model == @model
    assert row.usage["output_tokens"] == 7
    assert row.usage["cache_read_tokens"] == 11

    count = relay(token, path: @path <> "/count_tokens")
    assert count.status == 200
    assert count.resp_body == ~s({ "input_tokens": 14 })

    assert_receive {:anthropic_wire, "api.anthropic.com", "/v1/messages/count_tokens", _, _,
                    @body}

    assert settled(count).requested_model == @model
  end

  @tag :tmp_dir
  test "redirects, exhaustion, and upstream errors cannot substitute another response or attempt",
       %{tmp_dir: dir} do
    %{token: token} = configure(dir)

    for {scenario, status, message} <- [
          {"redirect", 307, "redirect"},
          {"missing-model", 404, "no such model"},
          {"exhausted", 429, "plan exhausted"},
          {"server-error", 529, "failed for"}
        ] do
      body = String.replace(@body, ~s("messages"), ~s("stream": true, "messages"))
      response = relay(token, body: body, beta: scenario)
      assert response.status == status
      assert response.resp_body =~ message
      assert get_resp_header(response, "location") == []
      assert_receive {:anthropic_wire, "api.anthropic.com", "/v1/messages", "beta=true", _, ^body}
      refute_received {:anthropic_wire, _, _, _, _, _}
      refute_received {:stub_hit, _, _}

      row = settled(response)
      assert row.http_status == status
      assert row.status == "upstream_error"
      assert [%{"target" => %{"model" => @model}}] = row.routing_decision["attempts"]

      if status == 429 do
        assert get_resp_header(response, "retry-after") == ["45"]
        assert get_resp_header(response, "anthropic-ratelimit-unified-status") == ["rejected"]

        assert response.resp_body ==
                 ~s({ "type": "error", "error": {"type": "rate_limit_error", "message": "plan exhausted"} })
      end
    end
  end

  @tag :tmp_dir
  test "refuses Ixway aliases, duplicate models and stripped credentials without dispatch",
       %{tmp_dir: dir} do
    %{token: token} = configure(dir)

    assert relay(token, body: String.replace(@body, @model, "claude-fixture-alias")).status == 404

    assert relay(token,
             body: String.replace(@body, ~s("model"), ~s("mod\\u0065l": "other", "model"))
           ).status == 400

    for auth <- [nil, "Bearer sk-ant-api-synthetic-paid-key", "Bearer " <> token] do
      assert relay(token, authorization: auth).status == 401
    end

    assert relay(nil).status == 401
    refute_received {:anthropic_wire, _, _, _, _, _}
    refute_received {:stub_hit, _, _}
  end

  @tag :tmp_dir
  test "drops Connection-nominated fields on both legs and refuses nominated authorization",
       %{tmp_dir: dir} do
    %{token: token} = configure(dir)

    response =
      relay(token,
        beta: "connection-fixture",
        headers: [
          {"connection", " X-Stainless-Nominated , x-APP "},
          {"connection", "AnThRoPiC-FiXtUrE-HoP"},
          {"x-stainless-nominated", "first hop"},
          {"x-app", "other hop"},
          {"anthropic-fixture-hop", "other field from second connection header"},
          {"anthropic-fixture-end", "end to end"}
        ]
      )

    assert response.status == 200
    assert_receive {:anthropic_wire, _, _, _, headers, @body}
    assert values(headers, "authorization") == [@bearer]
    assert values(headers, "anthropic-beta") == ["connection-fixture"]
    assert values(headers, "anthropic-version") == ["2023-06-01"]
    assert values(headers, "anthropic-fixture-end") == ["end to end"]

    for name <- ~w(connection x-stainless-nominated x-app anthropic-fixture-hop) do
      assert values(headers, name) == []
    end

    for name <- ~w(connection retry-after x-fixture-hop anthropic-fixture-hop) do
      assert get_resp_header(response, name) == []
    end

    assert get_resp_header(response, "anthropic-fixture-end") == ["end to end"]
    assert relay(token, headers: [{"connection", "AuThOrIzAtIoN"}]).status == 401
    refute_received {:anthropic_wire, _, _, _, _, _}
    refute_received {:stub_hit, _, _}
  end

  @tag :tmp_dir
  test "bounds the TLS pool, reuses completed connections and releases cancelled checkouts", %{
    tmp_dir: dir
  } do
    %{token: token} = configure(dir)
    timeout_key = "egress.pool_timeout_ms"
    SettingsCache.put(%Setting{key: timeout_key, value: %{"value" => 100}})
    on_exit(fn -> SettingsCache.delete(timeout_key) end)

    active = Task.async(fn -> relay(token, beta: "hold") end)
    assert_receive {:anthropic_wire, _, _, _, _, @body}, 1_000
    assert_receive {:anthropic_connection, port}
    assert_receive {:anthropic_holding, provider}

    blocked = relay(token)
    assert blocked.status == 529
    assert get_resp_header(blocked, "retry-after") == ["5"]
    assert blocked.resp_body =~ "gateway upstream connection pool at capacity"
    assert settled(blocked).status == "gateway_error"
    refute_received {:anthropic_wire, _, _, _, _, _}
    refute_received {:stub_hit, _, _}

    send(provider, :release)
    assert Task.await(active).status == 200
    other_bearer = "Bearer sk-ant-oat01-synthetic-other-subscription"
    assert relay(token, authorization: other_bearer).status == 200
    assert_receive {:anthropic_wire, _, _, _, headers, @body}
    assert values(headers, "authorization") == [other_bearer]
    assert_receive {:anthropic_connection, ^port}

    {caller, monitor} = spawn_monitor(fn -> relay(token, beta: "hold") end)
    assert_receive {:anthropic_wire, _, _, _, _, @body}, 1_000
    assert_receive {:anthropic_connection, ^port}
    assert_receive {:anthropic_holding, provider}

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    send(provider, :release)

    assert relay(token).status == 200
    assert_receive {:anthropic_wire, _, _, _, _, @body}
    assert_receive {:anthropic_connection, recovered_port}
    assert recovered_port != port
  end

  @tag :tmp_dir
  test "does not publish the bearer in Ixway settlement, Phoenix endpoint or Finch events", %{
    tmp_dir: dir
  } do
    %{token: token} = configure(dir)
    "Bearer " <> secret = @bearer
    settled_event = Observe.event()

    finch_events =
      for span <- [:request, :queue, :send, :recv],
          edge <- [:start, :stop, :exception],
          do: [:finch, span, edge]

    endpoint_events = for edge <- [:start, :stop], do: [:phoenix, :endpoint, edge]
    attach_telemetry([settled_event | endpoint_events ++ finch_events])

    response = relay(token, beta: "server-error", headers: [{"x-fixture-echo", secret}])
    assert response.status == 529
    assert_receive {:anthropic_wire, _, _, _, headers, @body}
    assert values(headers, "authorization") == [@bearer]

    request_id = get_resp_header(response, "x-ixway-request-id") |> List.first()

    assert_receive {:relay_telemetry, ^settled_event, _,
                    %{envelope: %{request_ids: %{ours: ^request_id}} = envelope}}

    assert envelope.request_ids.upstream_credential_fp == Observe.credential_fingerprint(@bearer)
    assert values(envelope.request_headers, "authorization") == []
    assert :binary.match(:erlang.term_to_binary(envelope), secret) == :nomatch

    assert_receive {:relay_telemetry, [:phoenix, :endpoint, :start], _,
                    %{conn: %{req_headers: []}}}

    assert_receive {:relay_telemetry, [:phoenix, :endpoint, :stop], _,
                    %{conn: %{req_headers: [], status: 529}}}

    refute_received {:relay_telemetry, [:finch | _], _, _}

    ordinary =
      :post
      |> conn("/v1/messages", @body)
      |> put_req_header("x-ixway-key", token)
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call([])

    assert ordinary.status == 200
    assert_receive {:relay_telemetry, [:phoenix, :endpoint, :start], _, %{conn: %Plug.Conn{}}}
    assert_receive {:relay_telemetry, [:finch, :request, :start], _, %{request: %Finch.Request{}}}
  end

  @tag :tmp_dir
  test "normalizes relay paths before redacting endpoint telemetry and generating log IDs", %{
    tmp_dir: dir
  } do
    %{token: token} = configure(dir)
    "Bearer " <> secret = @bearer
    endpoint_events = for edge <- [:start, :stop], do: [:phoenix, :endpoint, edge]
    attach_telemetry(endpoint_events)

    metrics = Enum.filter(Telemetry.metrics(), &(&1.event_name in endpoint_events))
    history = start_supervised!({MetricsHistory, metrics: metrics, name: nil})

    paths = [
      @path,
      "/v1" <> @path,
      "/V1" <> @path,
      "/v1/V1/v1" <> @path,
      @path <> "/count_tokens",
      "//v1" <> @path <> "/count_tokens"
    ]

    logs =
      capture_log([metadata: [:request_id]], fn ->
        for path <- paths, {credential, status} <- [{token, 200}, {nil, 401}] do
          response = relay(credential, path: path, headers: [{"x-request-id", "echo-" <> secret}])
          assert response.status == status
          assert [generated_id] = get_resp_header(response, "x-request-id")
          assert Logger.metadata()[:request_id] == generated_id
          refute generated_id =~ secret
          Logger.warning("relay correlation fixture")

          assert_receive {:relay_telemetry, [:phoenix, :endpoint, :start],
                          %{system_time: system_time}, %{conn: start}}

          assert is_integer(system_time)

          assert_receive {:relay_telemetry, [:phoenix, :endpoint, :stop], %{duration: duration},
                          %{conn: stop}}

          assert duration >= 0
          assert stop.status == status

          for conn <- [start, stop] do
            assert conn.req_headers == []
            assert conn.resp_headers == []
            assert conn.private == %{}
            assert :binary.match(:erlang.term_to_binary(conn), secret) == :nomatch
          end
        end
      end)

    assert logs =~ "request_id="
    assert logs =~ "relay correlation fixture"
    refute logs =~ secret

    ordinary_id = "client-supplied-ordinary-request-id"

    ordinary =
      :post
      |> conn("/v1/messages", @body)
      |> put_req_header("x-ixway-key", token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-request-id", ordinary_id)
      |> Endpoint.call([])

    assert ordinary.status == 200
    assert Logger.metadata()[:request_id] == ordinary_id
    assert get_resp_header(ordinary, "x-request-id") == [ordinary_id]
    assert_receive {:relay_telemetry, [:phoenix, :endpoint, :start], _, %{conn: start}}
    assert get_req_header(start, "x-request-id") == [ordinary_id]
    assert_receive {:relay_telemetry, [:phoenix, :endpoint, :stop], _, %{conn: %{status: 200}}}

    for metric <- metrics do
      assert length(MetricsHistory.history(metric, history)) == 2 * length(paths) + 1
    end
  end

  test "protects the native bearer and request ID when the subscription URL is rejected" do
    "Bearer " <> secret = @bearer

    attach_telemetry([
      [:phoenix, :endpoint, :start],
      [:phoenix, :endpoint, :stop],
      [:phoenix, :error_rendered]
    ])

    paths = ~w(
      /v1//claude-subscription/v1/messages
      /%63laude-subscription/v1/messages
      /v1/%63laude-subscription/v1/messages
      /v1/%2563laude-subscription/v1/messages
      /v1/ClAuDe-SuBsCrIpTiOn/v1/messages
      /v1/no-such-endpoint
    )

    logs =
      capture_log([metadata: [:request_id]], fn ->
        for {path, authorization} <-
              Enum.zip(paths, [
                "Bearer  " <> secret,
                "Bearer\t" <> secret,
                "bEaReR " <> secret,
                " \tBearer \t" <> secret <> "\t ",
                "BEARER " <> secret,
                @bearer
              ]) do
          response =
            relay(nil,
              path: path,
              authorization: authorization,
              headers: [{"x-request-id", secret}, {"x-fixture-echo", secret}]
            )

          assert response.status == 404
          assert [generated_id] = get_resp_header(response, "x-request-id")
          assert Logger.metadata()[:request_id] == generated_id
          refute generated_id =~ secret
          Logger.warning("rejected subscription request correlation fixture")

          assert_receive {:relay_telemetry, [:phoenix, :endpoint, :start], _, %{conn: start}}

          assert_receive {:relay_telemetry, [:phoenix, :endpoint, :stop], _,
                          %{conn: %{status: 404} = stop}}

          for conn <- [start, stop] do
            assert conn.req_headers == []
            assert conn.private == %{}
            assert :binary.match(:erlang.term_to_binary(conn), secret) == :nomatch
          end
        end

        # The bare percent-encoded prefix reaches Phoenix's normal 404
        # renderer, which publishes a separate event with the failed conn.
        assert_receive {:relay_telemetry, [:phoenix, :error_rendered], _,
                        %{
                          status: 404,
                          conn: %{request_path: "/%63laude-subscription/v1/messages"}
                        } =
                          error}

        assert :binary.match(:erlang.term_to_binary(error), secret) == :nomatch
      end)

    assert logs =~ "request_id="
    refute logs =~ secret
  end

  @tag :tmp_dir
  test "recognizes native Authorization with whitespace and rejects duplicate credentials", %{
    tmp_dir: dir
  } do
    %{token: token} = configure(dir)
    "Bearer " <> secret = @bearer
    attach_telemetry([[:phoenix, :endpoint, :start], [:phoenix, :endpoint, :stop]])

    response = relay(token, authorization: " \tbEaReR\t  " <> secret <> " \t")
    assert response.status == 200
    assert_receive {:anthropic_wire, _, _, _, headers, @body}
    assert values(headers, "authorization") == [@bearer]
    assert ClaudeSubscriptionCredential.redact(@bearer) == @bearer

    # The native field is deliberately second. Neither a paid-looking first
    # field nor a second native field may make it to the upstream fixture.
    for first <- ["Bearer sk-ant-api-synthetic-other", @bearer] do
      response =
        relay(token,
          authorization: first,
          headers: [{"authorization", "Bearer\t" <> secret}, {"x-request-id", secret}]
        )

      assert response.status == 401
      assert get_req_header(response, "authorization") == ["[REDACTED]", "[REDACTED]"]
      refute_received {:anthropic_wire, _, _, _, _, _}
    end

    for _ <- 1..3, edge <- [:start, :stop] do
      assert_receive {:relay_telemetry, [:phoenix, :endpoint, ^edge], _, metadata}
      assert :binary.match(:erlang.term_to_binary(metadata), secret) == :nomatch
    end
  end

  test "Phoenix sees only the redacted connection on matched routes and exceptions" do
    "Bearer " <> secret = @bearer
    refute function_exported?(ClaudeSubscriptionCredential, :run_ingress_callbacks, 1)

    attach_telemetry(
      [
        [:phoenix, :endpoint, :start],
        [:phoenix, :endpoint, :stop],
        [:phoenix, :router_dispatch, :start],
        [:phoenix, :router_dispatch, :stop],
        [:phoenix, :router_dispatch, :exception],
        [:phoenix, :error_rendered]
      ],
      &__MODULE__.probe_router_access/4
    )

    encoded = String.replace_prefix(secret, "s", "%73")

    request =
      :get
      |> conn("/healthz?echo=#{secret}&encoded=#{encoded}")
      |> put_req_header("authorization", " \tbEaReR\t " <> secret <> "  ")
      |> put_req_header("x-request-id", "echo-" <> secret)
      |> put_req_header("x-fixture-echo", secret)

    assert Endpoint.call(request, []).status == 200

    for event <- [[:phoenix, :router_dispatch, :start], [:phoenix, :router_dispatch, :stop]] do
      assert_receive {:relay_telemetry, ^event, _, %{conn: conn} = metadata}
      assert get_req_header(conn, "authorization") == ["[REDACTED]"]
      assert get_req_header(conn, "x-request-id") == []

      assert fetch_query_params(conn).query_params == %{
               "echo" => "[REDACTED]",
               "encoded" => "[REDACTED]"
             }

      assert :binary.match(:erlang.term_to_binary(metadata), secret) == :nomatch
    end

    for _ <- 1..2 do
      assert_receive {:native_credential_access, []}
      assert_receive {:native_credential_from_conn, nil}
    end

    assert_receive {:relay_telemetry, [:phoenix, :endpoint, :start], _, start}
    assert_receive {:relay_telemetry, [:phoenix, :endpoint, :stop], _, stop}
    assert :binary.match(:erlang.term_to_binary([start, stop]), secret) == :nomatch

    Phoenix.ConnTest.assert_error_sent(500, fn ->
      request
      |> register_before_send(fn
        %{status: 200} -> raise "fixture response failure for #{secret}"
        conn -> conn
      end)
      |> Endpoint.call([])
    end)

    for event <- [
          [:phoenix, :endpoint, :start],
          [:phoenix, :endpoint, :stop],
          [:phoenix, :router_dispatch, :start]
        ] do
      assert_receive {:relay_telemetry, ^event, _, metadata}
      assert :binary.match(:erlang.term_to_binary(metadata), secret) == :nomatch
    end

    for event <- [[:phoenix, :router_dispatch, :exception], [:phoenix, :error_rendered]] do
      assert_receive {:relay_telemetry, ^event, _, %{conn: failed_conn} = metadata}
      assert get_req_header(failed_conn, "authorization") == ["[REDACTED]"]
      assert Exception.message(metadata.reason) =~ "fixture response failure for [REDACTED]"
      assert :binary.match(:erlang.term_to_binary(metadata), secret) == :nomatch
    end

    assert ClaudeSubscriptionCredential.redact(@bearer) == @bearer
  end

  test "removes native echoes from matched path parameters" do
    "Bearer " <> secret = @bearer
    attach_telemetry([[:phoenix, :router_dispatch, :start], [:phoenix, :router_dispatch, :stop]])
    encoded = String.replace_prefix(secret, "s", "%73")

    response =
      :get
      |> conn("/v1/ixway/missing/#{encoded}")
      |> put_req_header("authorization", @bearer)
      |> Endpoint.call([])

    assert response.status == 404

    for edge <- [:start, :stop] do
      assert_receive {:relay_telemetry, [:phoenix, :router_dispatch, ^edge], _,
                      %{conn: %{path_params: %{"path" => ["missing", "[REDACTED]"]}}} = metadata}

      assert :binary.match(:erlang.term_to_binary(metadata), secret) == :nomatch
    end
  end

  defp attach_telemetry(events, handler_fun \\ &__MODULE__.forward_event/4) do
    handler = make_ref()
    :ok = :telemetry.attach_many(handler, events, handler_fun, self())
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def probe_router_access([:phoenix, :router_dispatch, _] = event, measurements, metadata, owner) do
    exposed =
      for accessor <- [:authorization, :secrets],
          function_exported?(ClaudeSubscriptionCredential, accessor, 1),
          do: apply(ClaudeSubscriptionCredential, accessor, [metadata.conn])

    send(owner, {:native_credential_access, exposed})

    ClaudeSubscriptionCredential.protect(metadata.conn, fn conn, credential ->
      send(owner, {:native_credential_from_conn, credential})
      conn
    end)

    forward_event(event, measurements, metadata, owner)
  end

  def probe_router_access(event, measurements, metadata, owner),
    do: forward_event(event, measurements, metadata, owner)

  def forward_event(event, measurements, metadata, owner) do
    send(owner, {:relay_telemetry, event, measurements, metadata})
  end

  @tag :tmp_dir
  test "explicitly enabled capture and account exports exclude the synthetic bearer",
       %{tmp_dir: dir} do
    %{key: key, token: token, user: user} = configure(dir, raw_capture: true)
    "Bearer " <> secret = @bearer

    logs =
      capture_log(fn ->
        response = relay(token, beta: "server-error")
        assert response.status == 529
        assert response.resp_body =~ secret
        row = settled(response)
        assert row.upstream_credential_fp == Observe.credential_fingerprint(@bearer)
        refute inspect(row) =~ secret

        capture = Repo.get_by!(RawCapture, gateway_request_id: row.id)
        assert capture.request_headers["authorization"] =~ "<fp:"
        assert capture.response_headers["x-fixture-echo"] == "[REDACTED]"
        refute inspect(capture) =~ secret
        assert CaptureBody.request_body(capture) == @body
        refute CaptureBody.response_body(capture) =~ secret
      end)

    refute logs =~ secret
    scope = Scope.for_user(user)
    assert {:ok, snapshot} = DataExport.prepare(scope)
    assert {:ok, page} = DataExport.page(scope, snapshot.id, 1)
    assert Jason.encode!(page.records) =~ key.id
    refute Jason.encode!(page.records) =~ secret
  end

  defp configure(dir, opts \\ []) do
    fallback = StubProvider.start(notify: self(), always: "happy-json")
    {tls, _, _} = TestTLS.certificates(dir, "api.anthropic.com")

    server =
      start_supervised!(
        {Bandit,
         [plug: {FixtureAnthropic, %{owner: self(), fallback_url: fallback}}, scheme: :https] ++
           Keyword.delete(tls, :cacertfile)}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    :persistent_term.put(FixtureTCP, port)
    on_exit(fn -> :persistent_term.erase(FixtureTCP) end)

    start_supervised!({ClaudeSubscriptionTransport, name: __MODULE__.Pool, size: 1})

    transport_opts = [
      pool: __MODULE__.Pool,
      transport_opts: [tcp_module: FixtureTCP, cacertfile: tls[:cacertfile]]
    ]

    configure_env(ClaudeSubscriptionTransport, transport_opts)

    start_supervised!({Finch, name: __MODULE__.Finch})
    configure_env(:egress_pool, finch: __MODULE__.Finch)
    configure_env(ClaudeSubscriptionRelay, [models: [@model]] ++ opts)

    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "paid-fallback",
          dialect: :anthropic,
          base_url: fallback,
          auth: {:api_key, "sk-ant-api-fixture-fallback"},
          models: [@model, @alternative]
        }
      ],
      aliases: [
        %{
          name: "claude-fixture-alias",
          targets: [%{backend: "paid-fallback", model: @alternative}]
        }
      ],
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    user = AccountsFixtures.user_fixture(%{role: "owner"})

    {:ok, key, token} =
      Keys.create_key(Scope.for_user(user), %{
        name: "native-claude-subscription",
        raw_capture: true
      })

    %{key: key, token: token, user: user}
  end

  defp configure_env(name, opts) do
    original = Application.fetch_env(:ixway, name)
    Application.put_env(:ixway, name, opts)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, name, value)
        :error -> Application.delete_env(:ixway, name)
      end
    end)
  end

  defp relay(token, opts \\ []) do
    headers = [
      {"x-ixway-key", token},
      {"authorization", Keyword.get(opts, :authorization, @bearer)},
      {"anthropic-version", "2023-06-01"},
      {"anthropic-beta", Keyword.get(opts, :beta, "oauth-2025-04-20, prompt-caching-2024-07-31")},
      {"x-api-key", "sk-ant-api-synthetic-paid-key"},
      {"traceparent", "00-0123456789abcdef0123456789abcdef-123456789abcdef0-01"},
      {"content-type", "application/json"}
    ]

    :post
    |> conn(Keyword.get(opts, :path, @path) <> "?beta=true", Keyword.get(opts, :body, @body))
    |> Map.put(
      :req_headers,
      Enum.reject(headers, fn {_name, value} -> is_nil(value) end) ++
        Keyword.get(opts, :headers, [])
    )
    |> Endpoint.call([])
  end

  defp values(headers, name), do: for({^name, value} <- headers, do: value)

  defp settled(response) do
    [id] = get_resp_header(response, "x-ixway-request-id")
    Observe.sync()
    Repo.get!(RequestRecord, id)
  end
end
