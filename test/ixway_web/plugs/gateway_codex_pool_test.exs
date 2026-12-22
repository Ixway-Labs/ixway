defmodule IxwayWeb.Plugs.GatewayCodexPoolTest do
  use Ixway.DataCase, async: false
  import Plug.Conn
  import Plug.Test
  alias Ixway.ClosingAdapter
  alias Ixway.Codex.Contract
  alias Ixway.CodexStubProvider
  alias Ixway.Egress.TranslatedReasoning
  alias Ixway.Gateway.{Backend, CodexAccounts, Keys, Registry}
  alias Ixway.Gateway.Dispatch
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{Settings, SettingsCache}
  alias IxwayWeb.Plugs.Gateway

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    {:ok, key, token} = Keys.create_key(%{name: "codex-pool-e2e"})
    ids = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    now = System.system_time(:second)

    for id <- ids do
      claims = %{
        "exp" => now + 3600,
        "https://api.openai.com/auth" => %{"chatgpt_account_id" => id}
      }

      access = "test." <> Base.url_encode64(Jason.encode!(claims), padding: false) <> ".sig"

      CodexAccounts.put(id, %{
        revision: 1,
        state: "active",
        token_expires_at: now + 3600,
        access_token: access,
        provider_account_id: id,
        checked_at: now,
        policy: %{
          "key_ids" => [key.id],
          "models" => ["gpt-5-codex", "gpt-5.6-sol"],
          "foreground_reserve_percent" => 20
        },
        quota: %{
          "allowed" => true,
          "windows" => [%{"used_percent" => 10, "reset_at" => now + 300}]
        }
      })
    end

    backends =
      for id <- ids,
          do: %{
            id: "codex-" <> id,
            codex_account_id: id,
            provider: :openai_codex,
            models: ["gpt-5-codex", "gpt-5.6-sol"]
          }

    targets = for backend <- backends, do: %{backend: backend.id, model: "gpt-5-codex"}

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [%{name: "pool-test", targets: targets}],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    %{ids: ids, backends: backends, token: token, key: key}
  end

  defp stub_backend(backend, scenario) do
    url = CodexStubProvider.start(always: scenario, notify: self())
    # Test-only wire substitution AFTER production topology validation. No
    # configurable URL can redirect a managed account's credential in production.
    parsed = %{Backend.from_config!(backend) | base_url: url}
    :ok = Registry.put_backend(parsed)
  end

  defp request(token, stream, headers \\ [], overrides \\ %{}) do
    token
    |> request_conn(stream, headers, overrides)
    |> Gateway.call([])
  end

  defp request_conn(token, stream, headers, overrides) do
    conn =
      conn(
        :post,
        "/v1/chat/completions",
        Jason.encode!(
          Map.merge(
            %{
              "model" => "pool-test",
              "stream" => stream,
              "messages" => [%{"role" => "user", "content" => "Hello"}]
            },
            overrides
          )
        )
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)

    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
  end

  test "Chat sessions send a stable key to Codex and preserve a client cache key", %{
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    headers = [{"x-ixway-session-id", "cache-session"}]

    expected =
      "ixway-" <> Base.encode16(:crypto.hash(:sha256, key.id <> ":cache-session"), case: :lower)

    for stream <- [false, true] do
      assert request(token, stream, headers).status == 200
      assert_receive {:codex_stub_hit, "happy-stream", %{body: body}}
      assert Jason.decode!(body)["prompt_cache_key"] == expected
    end

    assert request(token, false, headers, %{"prompt_cache_key" => "client-owned"}).status == 200
    assert_receive {:codex_stub_hit, "happy-stream", %{body: body}}
    assert Jason.decode!(body)["prompt_cache_key"] == "client-owned"

    assert request(token, false, [{"x-ixway-session-id", "another-session"}]).status == 200
    assert_receive {:codex_stub_hit, "happy-stream", %{body: body}}
    refute Jason.decode!(body)["prompt_cache_key"] == expected

    {:ok, other_key, other_token} = Keys.create_key(%{name: "another-codex-cache-owner"})

    for backend <- [a, b] do
      snapshot = CodexAccounts.get(backend.codex_account_id)
      policy = Map.put(snapshot.policy, "key_ids", [key.id, other_key.id])
      CodexAccounts.put(backend.codex_account_id, %{snapshot | policy: policy})
    end

    assert request(other_token, false, headers).status == 200
    assert_receive {:codex_stub_hit, "happy-stream", %{body: body}}

    assert Jason.decode!(body)["prompt_cache_key"] ==
             Ixway.PromptCache.session_key(other_key.id, "cache-session")

    refute Jason.decode!(body)["prompt_cache_key"] == expected
  end

  test "a one-shot Chat request does not manufacture Codex session affinity", %{
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    assert request(token, false).status == 200
    assert_receive {:codex_stub_hit, "happy-stream", %{body: body}}
    refute Map.has_key?(Jason.decode!(body), "prompt_cache_key")
  end

  test "native Responses preserves custom exec definitions, history, and output through failover",
       %{
         backends: [a, b],
         token: token,
         ids: [first, second]
       } do
    stub_backend(a, "429")
    stub_backend(b, "custom-stream")

    tools = [
      %{
        "type" => "namespace",
        "name" => "functions",
        "tools" => [
          %{
            "type" => "custom",
            "name" => "exec",
            "description" => "Run JavaScript",
            "format" => %{"type" => "text"}
          }
        ]
      }
    ]

    input = [
      %{"type" => "additional_tools", "role" => "developer", "tools" => tools},
      %{"type" => "message", "role" => "developer", "content" => "Use exec for commands."},
      %{"type" => "message", "role" => "user", "content" => "Print the working directory"},
      %{
        "type" => "custom_tool_call",
        "call_id" => "previous",
        "name" => "exec",
        "namespace" => "functions",
        "input" => "text(1);"
      },
      %{"type" => "custom_tool_call_output", "call_id" => "previous", "output" => "1"},
      %{"type" => "reasoning", "encrypted_content" => "provider-issued", "summary" => []}
    ]

    body = %{
      "model" => "pool-test",
      "input" =>
        input ++
          [
            %{
              "type" => "reasoning",
              "encrypted_content" => TranslatedReasoning.marker(),
              "summary" => []
            }
          ],
      "stream" => true,
      "prompt_cache_key" => "codex-thread",
      "reasoning" => %{"effort" => "high"},
      "store" => true
    }

    response =
      conn(:post, "/v1/responses", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-openai-internal-codex-responses-lite", "true")
      |> put_req_header("thread-id", "codex-thread")
      |> Gateway.call([])

    assert response.status == 200
    assert response.resp_body == IO.iodata_to_binary(CodexStubProvider.custom_stream_chunks())
    assert_receive {:codex_stub_hit, "429", %{headers: first_headers}}
    assert {"chatgpt-account-id", first} in first_headers

    assert_receive {:codex_stub_hit, "custom-stream",
                    %{body: upstream, headers: headers, path: path}}

    assert path == "/codex/responses"
    assert {"chatgpt-account-id", second} in headers
    assert {"x-openai-internal-codex-responses-lite", "true"} in headers
    assert {"thread-id", "codex-thread"} in headers
    refute inspect(headers) =~ token
    upstream = Jason.decode!(upstream)
    assert upstream["input"] == input
    assert upstream["prompt_cache_key"] == "codex-thread"
    assert upstream["reasoning"] == %{"effort" => "high"}
    assert upstream["model"] == "gpt-5-codex"
    assert upstream["store"] == false
    Observe.sync()
    [row] = Repo.all(RequestRecord)
    refute row.interrupted
    assert row.cost_basis == "subscription_unallocated"
    assert row.usage["cache_read_tokens"] == 24_000
  end

  test "standard Responses tools receive the Codex lite adaptation once", %{
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "custom-stream")
    stub_backend(b, "custom-stream")
    tools = [%{"type" => "custom", "name" => "exec", "format" => %{"type" => "text"}}]

    body = %{
      "model" => "gpt-5.6-sol",
      "input" => "Run a command",
      "instructions" => "Use exec.",
      "tools" => tools,
      "stream" => true,
      "max_output_tokens" => 100
    }

    response =
      conn(:post, "/v1/responses", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-ixway-session-id", "standard-responses")
      |> Gateway.call([])

    assert response.status == 200
    assert_receive {:codex_stub_hit, "custom-stream", %{body: upstream, headers: headers}}
    upstream = Jason.decode!(upstream)
    assert {"x-openai-internal-codex-responses-lite", "true"} in headers

    assert [
             %{"type" => "additional_tools", "tools" => ^tools},
             %{"role" => "developer"},
             %{"role" => "user", "content" => [%{"text" => "Run a command"}]}
           ] = upstream["input"]

    assert upstream["prompt_cache_key"] ==
             Ixway.PromptCache.session_key(key.id, "standard-responses")

    refute Map.has_key?(upstream, "tools")
    refute Map.has_key?(upstream, "max_output_tokens")
  end

  test "buffered Responses retains custom items and tool namespaces", %{
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "custom-stream")
    stub_backend(b, "custom-stream")

    tools = [
      %{
        "type" => "namespace",
        "name" => "functions",
        "tools" => [%{"type" => "custom", "name" => "exec", "format" => %{"type" => "text"}}]
      }
    ]

    body = %{
      "model" => "pool-test",
      "input" => "Run a command",
      "tools" => tools,
      "stream" => false
    }

    response =
      conn(:post, "/v1/responses", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Gateway.call([])

    assert response.status == 200
    assert get_resp_header(response, "content-type") == ["application/json; charset=utf-8"]
    output = Jason.decode!(response.resp_body)

    assert [%{"type" => "custom_tool_call", "namespace" => "functions", "input" => program}] =
             output["output"]

    assert program == "const result = await tools.exec_command({cmd: \"pwd\"});\ntext(result);"
    assert_receive {:codex_stub_hit, "custom-stream", %{body: raw}}
    upstream = Jason.decode!(raw)
    assert upstream["tools"] == tools
    assert upstream["stream"] == true
    Observe.sync()
    [row] = Repo.all(RequestRecord)
    assert row.usage["cache_read_tokens"] == 24_000
  end

  for scenario <- ["failed-stream", "error-stream", "incomplete-stream"] do
    test "Responses #{scenario} records its application outcome without replay", %{
      backends: [a, b],
      token: token
    } do
      scenario = unquote(scenario)
      stub_backend(a, scenario)
      stub_backend(b, scenario)
      body = %{"model" => "pool-test", "input" => "Hello", "stream" => true}

      response =
        conn(:post, "/v1/responses", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> token)
        |> Gateway.call([])

      assert response.status == 200
      assert_receive {:codex_stub_hit, ^scenario, _}
      refute_receive {:codex_stub_hit, _, _}
      Observe.sync()
      [row] = Repo.all(RequestRecord)

      if scenario == "incomplete-stream" do
        assert row.status == "ok"
        assert row.error == nil
      else
        assert row.status == "upstream_error"
        assert row.error["code"] == "server_error"
        assert row.error["message"] == "synthetic failure"
      end

      assert row.interrupted == (scenario == "error-stream")
    end
  end

  test "Chat to Codex retains stable developer prefix boundaries across turns and account selection",
       %{backends: [a, b], token: token, key: key} do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    stable = String.duplicate("Stable project instructions. ", 80)

    for model <- ["gpt-5-codex", "gpt-5.6-sol"], stream <- [false, true] do
      wires =
        for turn <- [1, 2] do
          messages = [
            %{
              "role" => "developer",
              "content" => [
                %{
                  "type" => "text",
                  "text" => stable,
                  "prompt_cache_breakpoint" => %{"mode" => "explicit"}
                }
              ]
            },
            %{"role" => "developer", "content" => "Current work: #{turn}"},
            %{"role" => "user", "content" => "Continue"}
          ]

          assert request(token, stream, [{"x-ixway-session-id", "prefix-canary"}], %{
                   "model" => model,
                   "messages" => messages
                 }).status == 200

          assert_receive {:codex_stub_hit, "happy-stream", %{body: raw}}
          Jason.decode!(raw)
        end

      [first, second] = wires

      for wire <- wires do
        developers =
          Enum.filter(
            wire["input"],
            &(&1["role"] == "developer" and &1["type"] != "additional_tools")
          )

        assert length(developers) == 2

        assert hd(developers)["content"] == [
                 %{
                   "type" => "input_text",
                   "text" => stable,
                   "prompt_cache_breakpoint" => %{"mode" => "explicit"}
                 }
               ]

        assert wire["prompt_cache_key"] == Ixway.PromptCache.session_key(key.id, "prefix-canary")
      end

      assert hd(first["input"]) == hd(second["input"])
      refute first["input"] == second["input"]
    end
  end

  defp set_state(ids, state) do
    for id <- ids do
      snapshot = CodexAccounts.get(id)
      CodexAccounts.put(id, %{snapshot | state: state, revision: snapshot.revision + 1})
    end
  end

  test "discovery respects a managed account's key policy and active state", %{
    token: token,
    ids: ids
  } do
    {:ok, _other_key, other_token} = Keys.create_key(%{name: "outside-codex-policy"})

    allowed =
      conn(:get, "/v1/models")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Gateway.call([])

    assert allowed.status == 200
    allowed_ids = Jason.decode!(allowed.resp_body)["data"] |> Enum.map(& &1["id"])
    assert "gpt-5-codex" in allowed_ids
    assert "pool-test" in allowed_ids

    denied =
      conn(:get, "/v1/models")
      |> put_req_header("authorization", "Bearer " <> other_token)
      |> Gateway.call([])

    assert denied.status == 200
    assert Jason.decode!(denied.resp_body)["data"] == []

    for id <- ids do
      snapshot = CodexAccounts.get(id)
      CodexAccounts.put(id, %{snapshot | state: "paused", revision: snapshot.revision + 1})
    end

    paused =
      conn(:get, "/v1/models")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Gateway.call([])

    assert paused.status == 200
    assert Jason.decode!(paused.resp_body)["data"] == []
  end

  defp drop_key(id, key_id) do
    snapshot = CodexAccounts.get(id)
    policy = Map.update!(snapshot.policy, "key_ids", &List.delete(&1, key_id))
    CodexAccounts.put(id, %{snapshot | policy: policy})
  end

  test "an account whose policy refuses the key is not a candidate, so it is never tried", %{
    ids: [first, second],
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "429")
    stub_backend(b, "happy-stream")
    drop_key(first, key.id)

    assert request(token, false).status == 200
    assert_receive {:codex_stub_hit, "happy-stream", _}
    refute_received {:codex_stub_hit, "429", _}

    Observe.sync()
    [row] = Repo.all(RequestRecord)
    assert row.routing_decision["feature_values"]["codex_account_id"] == second

    assert [%{"target" => %{"backend" => backend}, "reason" => "key_not_allowed"}] =
             row.routing_decision["excluded"]

    assert backend == a.id
    assert [%{"backend" => only}] = row.routing_decision["candidates"]
    assert only == b.id
  end

  test "when every account refuses the key, dispatch still refuses and says why", %{
    ids: ids,
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    for id <- ids, do: drop_key(id, key.id)

    response = request(token, false)
    assert response.status == 503
    refute_received {:codex_stub_hit, _, _}
    assert response.resp_body =~ "this key is not allowed to use the account"
  end

  test "account 429 fails over before delivery; translated response and settlement retain the serving account",
       %{ids: [first, second], backends: [a, b], token: token} do
    stub_backend(a, "429")
    stub_backend(b, "happy-stream")
    response = request(token, false)
    assert response.status == 200
    assert response.resp_body =~ "Hello"
    assert_receive {:codex_stub_hit, "429", %{headers: first_headers}}
    assert_receive {:codex_stub_hit, "happy-stream", %{headers: second_headers, body: body}}
    assert {"chatgpt-account-id", first} in first_headers
    assert {"chatgpt-account-id", second} in second_headers
    refute inspect(second_headers) =~ token
    assert Jason.decode!(body)["stream"]
    assert CodexAccounts.blocked?(first, 1)
    Observe.sync()
    [row] = Repo.all(RequestRecord)
    assert row.routing_decision["feature_values"]["codex_account_id"] == second
    assert row.unpriced
    assert row.cost_usd == nil
    assert row.cost_basis == "subscription_unallocated"
  end

  test "streamed generation retains the client dialect", %{backends: [a, b], token: token} do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    response = request(token, true)
    assert response.status == 200
    assert response.resp_body =~ "chat.completion.chunk"
    assert response.resp_body =~ "[DONE]"
    refute response.resp_body =~ ~s("error")
  end

  test "a stream the upstream cut carries an in-band error and no [DONE]", %{
    backends: [a, b],
    token: token
  } do
    # A Codex stream that ends with a 200 and no content, finish or usage
    # leaves the client unable to tell a cut connection from a model that
    # answered nothing. The translated path says so in the client's own
    # dialect (ADR-0173) and settles the turn as an upstream error.
    stub_backend(a, "interrupted-stream")
    stub_backend(b, "interrupted-stream")
    response = request(token, true)

    assert response.status == 200
    assert response.resp_body =~ "chat.completion.chunk"
    refute response.resp_body =~ "[DONE]"

    [error_frame] =
      response.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.filter(&String.contains?(&1, ~s("error")))

    error = Jason.decode!(String.trim_leading(error_frame, "data: "))["error"]
    assert error["type"] == "api_error"
    assert error["message"] =~ "before its terminal event"

    Observe.sync()
    [row] = Repo.all(RequestRecord)
    assert row.status == "upstream_error"
    assert row.interrupted
  end

  test "expired account auth fails over without exposing its credential", %{
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "401")
    stub_backend(b, "happy-stream")
    response = request(token, false)
    assert response.status == 200
    assert_receive {:codex_stub_hit, "401", _}
    assert_receive {:codex_stub_hit, "happy-stream", _}
  end

  test "Responses HTTP streaming works, but server-side continuation is explicitly refused", %{
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")

    body = %{
      "model" => "pool-test",
      "stream" => true,
      "input" => [%{"role" => "user", "content" => "Hello"}]
    }

    invoke = fn body ->
      conn(:post, "/v1/responses", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Gateway.call([])
    end

    response = invoke.(body)
    assert response.status == 200
    assert response.resp_body =~ "response.content_part.added"
    assert response.resp_body =~ "response.completed"
    assert_receive {:codex_stub_hit, "happy-stream", _}
    # Every way of continuing provider-stored context is passed over by each
    # pooled account; with no other candidate, the pool's own answer speaks.
    for continuation <- [
          %{"previous_response_id" => "resp_existing"},
          %{"conversation" => "conv_existing"},
          %{"input" => [%{"type" => "item_reference", "id" => "msg_existing"} | body["input"]]},
          %{"input" => [%{"id" => "msg_existing"} | body["input"]]}
        ] do
      rejected = invoke.(Map.merge(body, continuation))
      assert rejected.status == 400
      message = Jason.decode!(rejected.resp_body)["error"]["message"]
      assert message =~ "full conversation"

      assert message =~
               "An input item with an id and no type or role is read as an item_reference"

      refute_receive {:codex_stub_hit, _, _}
      refute Registry.cooled_down?(a.id) or Registry.cooled_down?(b.id)
    end
  end

  test "unlisted keys cannot consume the pool", %{backends: [a, b]} do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    {:ok, _, token} = Keys.create_key(%{name: "not-authorized-for-codex"})
    started = System.monotonic_time(:millisecond)
    conn = request(token, false)

    # Availability, not a rate limit: the dialect's overloaded answer, with a
    # hint sized for an operator fixing the policy — and no wait, since
    # nothing an account does on its own lifts this cause.
    assert conn.status == 503
    assert get_resp_header(conn, "retry-after") == ["60"]
    assert System.monotonic_time(:millisecond) - started < 2_000

    # The client is told which of the account's checks refused it rather
    # than a bare "unavailable".
    message = Jason.decode!(conn.resp_body)["error"]["message"]
    assert message =~ "No pooled Codex account could take this request"
    assert message =~ "this key is not allowed to use the account"
    refute message =~ "codex_account_unavailable"
    refute_receive {:codex_stub_hit, _, _}
  end

  test "stream setup reports exhausted capacity and the earliest pool recovery", %{
    ids: [first, second],
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    now = System.system_time(:second)
    set_exhausted(first, now + 300, "available")
    set_exhausted(second, now + 600, "depleted")

    conn = request(token, true)
    assert conn.status == 503
    assert [wait] = get_resp_header(conn, "retry-after")
    assert String.to_integer(wait) in 295..300

    assert %{
             "code" => "codex_quota_exhausted",
             "credit_state" => "available",
             "credit_admission" => "unauthorized",
             "retryable" => false,
             "reset_at" => reset
           } = Jason.decode!(conn.resp_body)["error"]

    assert reset == now + 300
    refute_receive {:codex_stub_hit, _, _}
  end

  test "an account requiring sign-in does not hide exhaustion of the usable pool", %{
    ids: [first, second],
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    reset = System.system_time(:second) + 600
    set_exhausted(first, reset, "depleted")
    set_state([second], "reauth_required")

    conn = request(token, true)
    assert conn.status == 503

    assert %{
             "code" => "codex_quota_exhausted",
             "credit_state" => "depleted",
             "retryable" => false,
             "reset_at" => ^reset
           } = Jason.decode!(conn.resp_body)["error"]

    refute_receive {:codex_stub_hit, _, _}
  end

  test "exhaustion preserves short retries while another account is being checked", %{
    ids: [first, second],
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    set_state([first], "pending")
    set_exhausted(second, System.system_time(:second) + 600, "depleted")

    conn = request(token, true)
    assert conn.status == 503
    assert get_resp_header(conn, "retry-after") == ["5"]
    refute Jason.decode!(conn.resp_body)["error"]["code"] == "codex_quota_exhausted"
    refute_receive {:codex_stub_hit, _, _}
  end

  test "exhaustion falls through to a configured account before any stream bytes", %{
    ids: [first, second],
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    set_exhausted(first, System.system_time(:second) + 300, "unknown")

    response = request(token, true)
    assert response.status == 200
    assert_receive {:codex_stub_hit, "happy-stream", %{headers: headers}}
    assert {"chatgpt-account-id", second} in headers
    refute_receive {:codex_stub_hit, _, _}
  end

  test "authorized paid capacity streams on the same account and settles unpriced", %{
    ids: [first, second],
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    authorize_paid_capacity(first, key)

    response = request(token, true)
    assert response.status == 200
    assert_receive {:codex_stub_hit, "happy-stream", %{headers: headers}}
    assert {"chatgpt-account-id", first} in headers
    refute_receive {:codex_stub_hit, _, _}

    Observe.sync()
    [record] = Repo.all(RequestRecord)
    assert record.backend_id == a.id
    assert record.cost_usd == nil
    assert record.unpriced

    assert record.routing_decision["feature_values"]["codex_cost_basis"] ==
             "codex_purchased_credits"

    assert request(token, true, [{"x-ixway-priority", "batch"}]).status == 200
    assert_receive {:codex_stub_hit, "happy-stream", %{headers: headers}}
    assert {"chatgpt-account-id", second} in headers
  end

  test "unknown, depleted and stale paid capacity do not dispatch to the exhausted account", %{
    ids: [first, second],
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")

    for state <- ["depleted", "unknown", "stale"] do
      authorize_paid_capacity(first, key)
      account = CodexAccounts.get(first)

      account =
        if state == "stale",
          do: %{account | checked_at: account.checked_at - 600},
          else: put_in(account.quota["purchased_credit_state"], state)

      CodexAccounts.put(first, account)

      assert request(token, true).status == 200
      assert_receive {:codex_stub_hit, "happy-stream", %{headers: headers}}
      assert {"chatgpt-account-id", second} in headers
      refute_receive {:codex_stub_hit, _, _}
    end
  end

  test "a provider spending cap sends paid demand to the eligible fallback", %{
    ids: [first, second],
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    authorize_paid_capacity(first, key, %{"reached" => true})

    assert request(token, true).status == 200
    assert_receive {:codex_stub_hit, "happy-stream", %{headers: headers}}
    assert {"chatgpt-account-id", second} in headers
    refute_receive {:codex_stub_hit, _, _}
  end

  test "a partial paid stream never replays on another account", %{
    ids: [first, _second],
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "interrupted-stream")
    stub_backend(b, "happy-stream")
    authorize_paid_capacity(first, key)

    response = request(token, true)
    assert response.status == 200
    assert response.resp_body =~ "chat.completion.chunk"
    assert_receive {:codex_stub_hit, "interrupted-stream", _}
    refute_receive {:codex_stub_hit, _, _}
  end

  test "a cancelled paid stream settles unpriced without dispatching to the fallback", %{
    ids: [first, _second],
    backends: [a, b],
    token: token,
    key: key
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    authorize_paid_capacity(first, key)

    token
    |> request_conn(true, [], %{})
    |> ClosingAdapter.wrap(1)
    |> Gateway.call([])

    assert_receive {:codex_stub_hit, "happy-stream", %{headers: headers}}
    assert {"chatgpt-account-id", first} in headers
    refute_receive {:codex_stub_hit, _, _}

    Observe.sync()

    assert [%{status: "client_cancelled", interrupted: true, cost_usd: nil, unpriced: true}] =
             Repo.all(RequestRecord)
  end

  defp authorize_paid_capacity(id, key, spend_control \\ nil) do
    model = "gpt-5-codex"
    now = System.system_time(:second)
    account = CodexAccounts.get(id)

    usage = %{
      "plan_type" => "pro",
      "rate_limit" => %{
        "allowed" => false,
        "limit_reached" => true,
        "primary_window" => %{"used_percent" => 100, "reset_at" => now + 300}
      },
      "credits" => %{"has_credits" => true, "unlimited" => false, "balance" => "5.25"},
      "spend_control" => spend_control
    }

    assert {:ok, quota} = Contract.account_quota(usage, now, account.provider_account_id)

    policy =
      Map.merge(account.policy, %{
        "purchased_credit_key_ids" => [key.id],
        "purchased_credit_models" => [model]
      })

    CodexAccounts.put(
      id,
      Map.merge(account, %{
        quota: quota,
        policy: policy,
        available_models: [model],
        models_checked_at: now
      })
    )
  end

  defp set_exhausted(id, reset_at, credit_state) do
    account = CodexAccounts.get(id)

    quota = %{
      "allowed" => false,
      "purchased_credit_state" => credit_state,
      "windows" => [%{"used_percent" => 100, "reset_at" => reset_at, "bucket" => "all-models"}]
    }

    :ok = CodexAccounts.put(id, %{account | quota: quota})
  end

  test "a request arriving while every account is being checked waits for the check", %{
    ids: ids,
    backends: [a, b],
    token: token
  } do
    # A policy edit can put the only account back to `pending`, and the check
    # takes seconds. A request arriving meanwhile waits for it: refused at
    # once with `retry-after: 1`, its retry would land in the same window and
    # the task would be lost.
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    set_state(ids, "pending")

    checker =
      Task.async(fn ->
        Process.sleep(300)
        set_state(ids, "active")
      end)

    conn = request(token, false)
    Task.await(checker)

    assert conn.status == 200
    assert conn.resp_body =~ "Hello"
    assert_receive {:codex_stub_hit, "happy-stream", _}

    Observe.sync()
    [row] = Repo.all(RequestRecord)
    assert row.status == "ok"
    assert row.routing_decision["feature_values"]["account_wait_ms"] >= 250
  end

  test "a check that outlasts the request's latency budget is refused with a short hint", %{
    ids: ids,
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    set_state(ids, "pending")

    started = System.monotonic_time(:millisecond)
    conn = request(token, false, [{"x-ixway-latency-slo-ms", "400"}])
    waited = System.monotonic_time(:millisecond) - started

    assert conn.status == 503
    assert get_resp_header(conn, "retry-after") == ["5"]

    assert Jason.decode!(conn.resp_body)["error"]["message"] =~
             "the account is still being checked"

    # It waited out the budget it was given, and not the full default.
    assert waited >= 300 and waited < 5_000
    refute_receive {:codex_stub_hit, _, _}
  end

  test "an account withdrawn during bounded waiting never reaches the provider", %{
    ids: [first, second],
    backends: [a, b],
    token: token
  } do
    stub_backend(a, "happy-stream")
    stub_backend(b, "happy-stream")
    CodexAccounts.put(first, %{CodexAccounts.get(first) | revision: 2, state: "paused"})

    Settings.put("routing.dispatch", %{
      b.id => %{"limit" => 1, "queue_limit" => 4, "wait_ms" => 2000}
    })

    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    {:ok, lease, 0} = Dispatch.acquire(b.id, :interactive, 0)
    task = Task.async(fn -> request(token, false) end)
    wait_for_queue(b.id)
    CodexAccounts.put(second, %{CodexAccounts.get(second) | revision: 2, state: "paused"})
    Dispatch.release(lease)
    conn = Task.await(task)
    assert conn.status == 503
    assert get_resp_header(conn, "retry-after") == ["60"]
    assert Jason.decode!(conn.resp_body)["error"]["message"] =~ "the account is paused"
    refute_receive {:codex_stub_hit, _, _}
  end

  defp wait_for_queue(backend) do
    Ixway.TestSync.await(Dispatch, fn -> Dispatch.snapshot(backend).queued == 1 end)
  end

  test "managed backend cannot change origin, provider or auth", %{backends: [a | _]} do
    for override <- [
          %{base_url: "https://elsewhere.invalid"},
          %{provider: :anthropic},
          %{auth: {:bearer, "other-token"}},
          %{id: "another-backend"}
        ] do
      assert_raise ArgumentError, fn -> Backend.from_config!(Map.merge(a, override)) end
    end
  end
end
