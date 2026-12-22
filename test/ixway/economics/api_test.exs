defmodule Ixway.Economics.APITest do
  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.IntentSessions
  alias Ixway.SystemOne.Admission
  alias IxwayWeb.EconomicsToken
  use IxwayWeb.ConnCase, async: false
  alias Ixway.Economics.{Quotes, SharedPricing, Tariffs}
  alias Ixway.Gateway.{Backend, Budget, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.Config
  alias Ixway.SystemOne.Inference

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    saved =
      for key <- [Tariffs.setting(), Config.setting()],
          do: {key, :ets.lookup(SettingsCache.table(), key)}

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()

      for {key, values} <- saved do
        :ets.delete(SettingsCache.table(), key)
        Enum.each(values, &:ets.insert(SettingsCache.table(), &1))
      end
    end)

    url = StubProvider.start(notify: self())

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "economic-stub",
          base_url: url,
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["claude-quote-1"]
        }
      ],
      intents: [
        %{
          name: "ixway/quote",
          capability: :standard,
          pin: true,
          targets: [%{backend: "economic-stub", model: "claude-quote-1"}]
        }
      ],
      declared_capabilities: [
        %{
          backend: "economic-stub",
          model: "claude-quote-1",
          class: :standard,
          capabilities: [:completion, :tools]
        }
      ],
      raw_capture: true
    )

    Registry.reload()

    {:ok, key, token} =
      Keys.create_key(%{name: "economics-#{System.unique_integer([:positive])}"})

    {:ok, other, other_token} =
      Keys.create_key(%{name: "other-#{System.unique_integer([:positive])}"})

    {:ok, _} =
      Settings.put(
        Tariffs.setting(),
        %{Tariffs.key(%{backend: "economic-stub", model: "claude-quote-1"}) => tariff()},
        nil
      )

    %{key: key, token: token, other: other, other_token: other_token}
  end

  defp tariff do
    %{
      "currency" => "USD",
      "source" => "fixture-v1",
      "effective_from" => "2026-01-01T00:00:00Z",
      "coverage" => "request",
      "catalog" => %{
        "adapter_version" => "1",
        "document_revision" => "fixture-pricing-revision",
        "provider" => "fixture",
        "model" => "claude-quote-1",
        "sources_checked_at" => "2026-09-22",
        "source_urls" => ["https://example.test/pricing"],
        "components" => [%{"id" => "input", "source" => "fixture"}]
      },
      "bounds" => %{
        "input_tokens" => 200_000,
        "output_tokens" => 4096,
        "source" => "fixture enforced limits"
      },
      "components" =>
        for(
          {meter, rate} <- [
            {"input", "2"},
            {"output", "10"},
            {"cache_read", "0.2"},
            {"cache_write", "3"},
            {"cache_write_5m", "3"},
            {"cache_write_1h", "4"}
          ],
          do: %{
            "id" => meter,
            "meter" => meter,
            "rate" => rate,
            "per" => 1_000_000,
            "charge_scope" => "full_request"
          }
        )
    }
  end

  defp body,
    do: %{
      "model" => "claude-quote-1",
      "max_tokens" => 100,
      "messages" => [%{"role" => "user", "content" => "hello"}]
    }

  defp call(token, method, path, body \\ nil, headers \\ []) do
    conn =
      build_conn()
      |> put_req_header("x-ixway-key", token)
      |> put_req_header("content-type", "application/json")

    conn = Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
    dispatch(conn, @endpoint, method, path, if(body, do: Jason.encode!(body), else: nil))
  end

  defp fetch_quote(token, body, options \\ %{}) do
    conn =
      call(
        token,
        :post,
        "/v1/ixway/quotes",
        Map.merge(%{"request" => body, "dialect" => "anthropic"}, options)
      )

    json_response(conn, 200)["data"]
  end

  defp receipt(token, conn) do
    [url] = get_resp_header(conn, "x-ixway-receipt-url")
    Observe.sync()
    call(token, :get, url) |> json_response(200) |> Map.fetch!("data")
  end

  test "preflight payloads and advice tickets are excluded from Phoenix parameter logging" do
    for path <- ["/v1/ixway/quotes", "/v1/ixway/compaction-advice"] do
      assert %{log: false} = Phoenix.Router.route_info(IxwayWeb.Router, "POST", path, "localhost")
    end
  end

  test "quote, bounded dispatch and key-owned receipt share one conditional tariff", %{
    token: token,
    other_token: other
  } do
    q = fetch_quote(token, body())
    assert q["cost"]["kind"] == "upper_bound"
    refute_received {:stub_hit, _, _}

    conn =
      call(token, :post, "/v1/messages", body(), [
        {"x-ixway-quote", q["token"]},
        {"x-ixway-max-cost-usd", "1"}
      ])

    assert conn.status == 200
    assert_receive {:stub_hit, _, hit}
    refute List.keymember?(hit.headers, "x-ixway-quote", 0)
    r = receipt(token, conn)
    assert r["route"] == %{"backend" => "economic-stub", "model" => "claude-quote-1"}
    assert r["quote"]["quote_id"] == q["quote_id"]

    assert r["tariffs"][Tariffs.key(r["route"])]["catalog"] ==
             hd(q["routes"])["tariff"]["catalog"]

    assert r["tariffs"][Tariffs.key(r["route"])]["catalog"]["document_revision"] ==
             "fixture-pricing-revision"

    assert r["cost"]["state"] == "known"
    refute Map.has_key?(r, "api_equivalent")
    assert r["usage_complete"]
    assert Decimal.equal?(Decimal.new(r["cost"]["amount"]), "0.002194")
    assert call(other, :get, hd(get_resp_header(conn, "x-ixway-receipt-url"))).status == 404
  end

  test "shared pricing quotes and settlement preserve the graph and confirmed context", %{
    token: token,
    other_token: other
  } do
    components =
      for {meter, rate} <- [{"input", 2}, {"output", 10}, {"cache_read", 0.2}],
          do: %{
            "id" => "token." <> meter,
            "kind" => "token",
            "unit" => "token",
            "rate" => rate,
            "per" => 1_000_000
          }

    doc = %{
      "currency" => "USD",
      "source" => "shared-fixture",
      "coverage" => "request",
      "effective_from" => "2026-01-01T00:00:00Z",
      "evaluator" => "req_llm",
      "pricing_context" => %{"pricing_period" => "peak"},
      "upstream_pricing" => %{
        "currency" => "USD",
        "components" =>
          components ++
            [
              %{
                "id" => "pricing.peak",
                "multiplier" => 2,
                "applies_to" => ["token.input"],
                "applies_when" => %{"pricing_period" => "peak"}
              }
            ]
      }
    }

    key = Tariffs.key(%{backend: "economic-stub", model: "claude-quote-1"})
    assert {:ok, _} = Settings.put(Tariffs.setting(), %{key => doc}, nil)

    q = fetch_quote(token, body())
    assert q["cost"]["kind"] == "estimate"
    assert hd(q["routes"])["upper_bound_usd"] == nil
    assert hd(q["routes"])["tariff"]["upstream_pricing"] == doc["upstream_pricing"]

    rejected =
      call(token, :post, "/v1/messages", body(), [
        {"x-ixway-quote", q["token"]},
        {"x-ixway-max-cost-usd", "1"}
      ])

    assert rejected.status == 409
    refute_received {:stub_hit, _, _}

    for {dialect, path} <- [
          {"anthropic", "/v1/messages"},
          {"openai_chat", "/v1/chat/completions"}
        ],
        stream <- [false, true] do
      request = Map.put(body(), "stream", stream)
      quote = fetch_quote(token, request, %{"dialect" => dialect})
      conn = call(token, :post, path, request, [{"x-ixway-quote", quote["token"]}])
      assert conn.status == 200
      r = receipt(token, conn)
      assert r["cost"]["state"] == "known"
      assert Decimal.equal?(Decimal.new(r["cost"]["amount"]), "0.003138")
      assert r["cost"]["details"]["pricing_context"] == doc["pricing_context"]
      assert r["cost"]["details"]["evaluator"] == SharedPricing.version()
      assert r["tariffs"][key]["upstream_pricing"] == doc["upstream_pricing"]
      assert call(other, :get, hd(get_resp_header(conn, "x-ixway-receipt-url"))).status == 404
    end
  end

  test "a key-owned subscription receipt exposes a catalog API equivalent separately from billed cost",
       %{key: key, token: token, other_token: other} do
    account_id = Ecto.UUID.generate()
    backend_id = "codex-receipt-#{account_id}"

    :ok =
      Registry.put_backend(%Backend{
        id: backend_id,
        provider: :openai_codex,
        codex_account_id: account_id
      })

    usage = %{
      "input_tokens" => 1_000_000,
      "output_tokens" => 500_000,
      "cache_read_tokens" => 200_000,
      "cache_write_tokens" => 0,
      "usage_complete" => true
    }

    row = subscription_request!(key.id, backend_id, "gpt-4.1", usage)
    path = "/v1/ixway/requests/#{row.id}"
    assert call(other, :get, path).status == 404

    data = call(token, :get, path) |> json_response(200) |> Map.fetch!("data")
    assert data["cost"]["state"] == "unknown"
    assert data["cost"]["amount"] == nil
    assert data["cost"]["basis"] == "subscription_unallocated"

    assert %{
             "state" => "estimated",
             "amount" => "5.7",
             "currency" => "USD",
             "basis" => "api_catalog_token_equivalent",
             "billed" => false,
             "reference_provider" => "openai",
             "reason" => nil,
             "excludes" => ["subscription_fee", "api_tool_fees", "api_storage_fees"]
           } = data["api_equivalent"]

    assert data["api_equivalent"]["reference_source"] =~ "openai/gpt-4.1"

    unknown = subscription_request!(key.id, backend_id, "uncatalogued-model", usage)

    missing =
      call(token, :get, "/v1/ixway/requests/#{unknown.id}")
      |> json_response(200)
      |> Map.fetch!("data")

    assert missing["api_equivalent"]["state"] == "unknown"
    assert missing["api_equivalent"]["amount"] == nil
    assert missing["api_equivalent"]["reason"] == "no_api_catalog_model"
  end

  test "settled GPT-6 subscription receipts use conditional API rates without billing the subscription",
       %{key: key, token: token} do
    account_id = Ecto.UUID.generate()
    backend_id = "codex-receipt-#{account_id}"

    :ok =
      Registry.put_backend(%Backend{
        id: backend_id,
        provider: :openai_codex,
        codex_account_id: account_id
      })

    usage = %{
      "input_tokens" => 1_000,
      "output_tokens" => 500,
      "usage_complete" => true
    }

    for {model, expected} <- [{"gpt-6-luna", "0.00035"}, {"gpt-6-sol", "0.007"}] do
      row = subscription_request!(key.id, backend_id, model, usage)

      data =
        call(token, :get, "/v1/ixway/requests/#{row.id}")
        |> json_response(200)
        |> Map.fetch!("data")

      assert data["usage_complete"] == true
      assert data["cost"]["reason"] == "subscription_unallocated"
      assert data["cost"]["amount"] == nil
      assert data["api_equivalent"]["state"] == "estimated"
      assert Decimal.eq?(Decimal.new(data["api_equivalent"]["amount"]), Decimal.new(expected))
      assert data["api_equivalent"]["billed"] == false
      assert data["api_equivalent"]["reference_source"] =~ "openai/#{model}"
    end
  end

  defp subscription_request!(key_id, backend_id, model, usage) do
    at = DateTime.utc_now()

    %RequestRecord{
      virtual_key_id: key_id,
      status: "ok",
      interrupted: false,
      requested_at: at,
      inserted_at: at,
      chain_id: "receipt-#{System.unique_integer([:positive])}",
      chain_seq: 1,
      idempotency_key: :crypto.strong_rand_bytes(32),
      row_hash: :crypto.strong_rand_bytes(32),
      unpriced: true,
      cost_basis: "subscription_unallocated",
      backend_id: backend_id,
      resolved_model: model,
      usage: usage,
      input_includes_cached: true
    }
    |> Repo.insert!()
  end

  test "body, key, ingress, query, cap and tariff changes fail before a socket opens", %{
    token: token,
    other_token: other
  } do
    q = fetch_quote(token, body())
    h = [{"x-ixway-quote", q["token"]}]
    assert call(token, :post, "/v1/messages", Map.put(body(), "max_tokens", 101), h).status == 409
    assert call(other, :post, "/v1/messages", body(), h).status == 409
    assert call(token, :post, "/v1/chat/completions", body(), h).status == 409
    assert call(token, :post, "/v1/messages?beta=unpriced", body(), h).status == 409

    assert call(token, :post, "/v1/messages", body(), h ++ [{"x-ixway-max-cost-usd", "0.001"}]).status ==
             409

    {:ok, _} = Settings.put(Tariffs.setting(), %{}, nil)
    assert call(token, :post, "/v1/messages", body(), h).status == 409
    refute_received {:stub_hit, _, _}
  end

  test "preflight does not create a session pin; dispatch commits it", %{token: token} do
    b = Map.put(body(), "model", "ixway/quote")
    session = Ecto.UUID.generate()
    headers = %{"x-ixway-session-id" => session}
    q = fetch_quote(token, b, %{"headers" => headers})
    assert IntentSessions.lookup(session, "ixway/quote") == :none

    conn =
      call(token, :post, "/v1/messages", b, [{"x-ixway-quote", q["token"]} | Map.to_list(headers)])

    assert conn.status == 200

    assert {:ok, %{model: "claude-quote-1"}} =
             IntentSessions.lookup(session, "ixway/quote")
  end

  test "missing output limits and extra charge surfaces never supply a dollar bound", %{
    token: token
  } do
    assert fetch_quote(token, Map.delete(body(), "max_tokens"))["cost"]["kind"] == "unknown"

    for field <- ~w(n best_of) do
      assert fetch_quote(token, Map.put(body(), field, 2))["cost"]["kind"] == "estimate"
    end

    assert fetch_quote(token, Map.put(body(), "max_completion_tokens", 5000))["cost"]["kind"] ==
             "estimate"

    b = Map.put(body(), "tools", [%{"name" => "search", "input_schema" => %{"type" => "object"}}])
    q = fetch_quote(token, b)
    assert q["cost"]["kind"] == "unknown"

    assert call(token, :post, "/v1/messages", b, [
             {"x-ixway-quote", q["token"]},
             {"x-ixway-max-cost-usd", "100"}
           ]).status == 409
  end

  test "pending reconciliation needs both the submitting key and signed reference", %{
    token: token,
    key: key,
    other_token: other
  } do
    id = Ecto.UUID.generate()
    conn = EconomicsToken.put_receipt(build_conn(), key.id, id)
    h = [{"x-ixway-receipt-token", hd(get_resp_header(conn, "x-ixway-receipt-token"))}]
    assert call(token, :get, "/v1/ixway/requests/" <> id, nil, h).status == 202
    assert call(other, :get, "/v1/ixway/requests/" <> id, nil, h).status == 404
    assert call(token, :get, "/v1/ixway/requests/" <> id).status == 404
  end

  test "compaction advice accounts for intervention costs and stays quote scoped", %{token: token} do
    q = fetch_quote(token, body())

    p = %{
      "quote" => q["token"],
      "input_tokens" => 100_000,
      "after_input_tokens" => 10_000,
      "expected_output_tokens" => 100,
      "summary_cost_usd" => "0.01"
    }

    advice =
      call(token, :post, "/v1/ixway/compaction-advice", p)
      |> json_response(200)
      |> Map.fetch!("data")

    assert advice["recommendation"] == "compact_now"
    assert advice["quote_id"] == q["quote_id"]

    advice =
      call(token, :post, "/v1/ixway/compaction-advice", Map.put(p, "summary_cost_usd", "1"))
      |> json_response(200)
      |> Map.fetch!("data")

    assert advice["recommendation"] == "keep"

    assert call(
             token,
             :post,
             "/v1/ixway/compaction-advice",
             Map.put(p, "summary_cost_usd", "1e-999999999")
           ).status == 422
  end

  test "public System One is explicitly key scoped, typed, quoted and reconciled without raw capture",
       ctx do
    configure_system_one(ctx.key)

    assert json_response(call(ctx.other_token, :get, "/v1/ixway/system-one/models"), 200)["data"] ==
             []

    [model] = json_response(call(ctx.token, :get, "/v1/ixway/system-one/models"), 200)["data"]
    assert model["id"] == "fixture-1"

    b = %{
      "model" => "fixture-1",
      "state" => "secret task text",
      "questions" => %{"useful" => %{"type" => "noul", "prompt" => "Is this useful?"}}
    }

    q = fetch_quote(ctx.token, b, %{"dialect" => "system_one"})
    assert q["cost"]["kind"] == "upper_bound"
    conn = call(ctx.token, :post, "/v1/systemone", b, [{"x-ixway-quote", q["token"]}])
    assert json_response(conn, 200)["answers"]["useful"]["noul"] == 0.98
    assert_receive {:system_one_call, "/v1/systemone", ^b}
    r = receipt(ctx.token, conn)
    assert r["cost"]["state"] == "known"
    assert Decimal.equal?(Decimal.new(r["cost"]["amount"]), "0.0002")
    row = Ixway.Repo.get!(Ixway.Observe.RequestRecord, r["request_id"])
    assert row.request_class == "utility"

    assert %{rows: [[0]]} =
             Ixway.Repo.query!(
               "SELECT count(*) FROM raw_captures WHERE gateway_request_id = $1",
               [Ecto.UUID.dump!(row.id)]
             )

    assert call(ctx.other_token, :post, "/v1/systemone", b).status == 403
    refute_received {:system_one_call, _, _}
  end

  test "typed provider identity and incomplete usage failures never fabricate a charge", ctx do
    configure_system_one(ctx.key, usage: %{})

    b = %{
      "model" => "fixture-1",
      "state" => "text",
      "questions" => %{"q" => %{"type" => "noul", "instructions" => "Is this text?"}}
    }

    conn = call(ctx.token, :post, "/v1/systemone", b)
    assert conn.status == 200
    assert receipt(ctx.token, conn)["cost"]["state"] == "unknown"
    assert_receive {:system_one_call, _, _}
    refute_received {:system_one_call, _, _}
  end

  test "Score legends and distributions survive the public boundary", ctx do
    answer = %{
      "type" => "score",
      "score" => 0.75,
      "confidence" => 0.75,
      "legend" => %{"0" => "poor", "1" => "good"},
      "probabilities" => %{"0" => 0.25, "1" => 0.75}
    }

    configure_system_one(ctx.key, answers: %{"quality" => answer})

    b = %{
      "model" => "fixture-1",
      "state" => "text",
      "questions" => %{"quality" => %{"type" => "score", "criteria" => ["poor", "good"]}}
    }

    conn = call(ctx.token, :post, "/v1/systemone", b)
    assert json_response(conn, 200)["answers"]["quality"] == answer
  end

  test "tariff expiry and tampered tickets are refused without dispatch", %{token: token} do
    b = body()
    q = fetch_quote(token, b)
    {:ok, claims} = EconomicsToken.verify(q["token"])

    expired =
      EconomicsToken.sign(
        Map.put(claims, "expires_at", DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -1)))
      )

    for ticket <- [expired, q["token"] <> "invalid"] do
      assert call(token, :post, "/v1/messages", b, [{"x-ixway-quote", ticket}]).status == 409
    end

    refute_received {:stub_hit, _, _}
  end

  test "tickets from an older pricing evaluator are refused before dispatch", %{token: token} do
    q = fetch_quote(token, body())
    {:ok, claims} = EconomicsToken.verify(q["token"])

    for previous <- [
          Map.delete(claims, "pricing_version"),
          Map.put(claims, "pricing_version", "older-evaluator"),
          # Signed before ADR-0277's web search meter and billed-mode guard.
          Map.put(
            claims,
            "pricing_version",
            "ixway-token-tariff-3/" <> SharedPricing.version()
          )
        ] do
      ticket = EconomicsToken.sign(previous)
      assert call(token, :post, "/v1/messages", body(), [{"x-ixway-quote", ticket}]).status == 409
      refute_received {:stub_hit, _, _}
    end
  end

  test "the typed request path reads no SQL", ctx do
    configure_system_one(ctx.key)
    owner = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _, _, m, _ -> if self() == owner, do: send(owner, {:sql, m.query}) end,
      nil
    )

    try do
      b = %{
        "model" => "fixture-1",
        "state" => "text",
        "questions" => %{"q" => %{"type" => "noul", "instructions" => "Is this text?"}}
      }

      assert call(ctx.token, :post, "/v1/systemone", b).status == 200
      refute_received {:sql, _}
    after
      :telemetry.detach(handler)
    end
  end

  test "model substitution is a single failed attempt and never a settled charge", ctx do
    configure_system_one(ctx.key, model: "wrong-model")

    b = %{
      "model" => "fixture-1",
      "state" => "text",
      "questions" => %{"q" => %{"type" => "noul", "instructions" => "Is this text?"}}
    }

    conn = call(ctx.token, :post, "/v1/systemone", b)
    assert conn.status == 502
    r = receipt(ctx.token, conn)
    refute r["usage_complete"]
    assert r["cost"]["amount"] == nil
    assert_receive {:system_one_call, _, _}
    refute_received {:system_one_call, _, _}
  end

  test "public inference respects the monitored concurrency limit before making a call", ctx do
    configure_system_one(ctx.key)
    {:ok, a} = Admission.acquire("public", 2)
    {:ok, b} = Admission.acquire("public", 2)

    try do
      body = %{
        "model" => "fixture-1",
        "state" => "text",
        "questions" => %{"q" => %{"type" => "noul", "instructions" => "Is this text?"}}
      }

      assert call(ctx.token, :post, "/v1/systemone", body).status == 429
      refute_received {:system_one_call, _, _}
    after
      Admission.release(a)
      Admission.release(b)
    end
  end

  test "a quote refuses a different captured tariff even if the live configuration matches",
       ctx do
    configure_system_one(ctx.key)

    b = %{
      "model" => "fixture-1",
      "state" => "text",
      "questions" => %{"q" => %{"type" => "noul", "instructions" => "Is this text?"}}
    }

    q = fetch_quote(ctx.token, b, %{"dialect" => "system_one"})
    {:ok, claims} = EconomicsToken.verify(q["token"])
    {:ok, plan} = Inference.preview(ctx.key, b)

    {:ok, decision} =
      Quotes.validate(
        claims,
        ctx.key,
        b,
        [{"x-ixway-ingress-contract", "system_one"}],
        plan.decision
      )

    assert Quotes.current?(decision, ctx.key)
    changed = put_in(decision.feature_values[:economics]["tariffs"], %{})
    refute Quotes.current?(changed, ctx.key)

    assert {:error, :stale_quote} =
             Inference.execute(ctx.key, b, %{plan | decision: changed}, Ecto.UUID.generate(), %{})

    refute_received {:system_one_call, _, _}
  end

  test "public profile rate refusal returns 429 without exposing the key", ctx do
    configure_system_one(ctx.key)
    p = Config.profiles()["public"] |> Map.put("calls_per_minute", 1)
    {:ok, _} = Settings.put(Config.setting(), %{ctx.key.id => p})

    b = %{
      "model" => "fixture-1",
      "state" => "text",
      "questions" => %{"q" => %{"type" => "noul", "instructions" => "Is this text?"}}
    }

    assert call(ctx.token, :post, "/v1/systemone", b).status == 200
    assert_receive {:system_one_call, _, _}
    conn = call(ctx.token, :post, "/v1/systemone", b)
    assert json_response(conn, 429)["error"]["type"] == "rate_limit_error"
    refute conn.resp_body =~ ctx.token
    refute_received {:system_one_call, _, _}
  end

  test "a spent budget is a 429 told not to retry, whose retry-after is the reset", _ctx do
    {:ok, key, token} =
      Keys.create_key(%{
        name: "economics-budget-#{System.unique_integer([:positive])}",
        budget_usd: "1.00",
        budget_window: "daily"
      })

    configure_system_one(key)
    now = DateTime.utc_now()

    Budget.record_spend(
      key.id,
      Budget.window_key("daily", now),
      1_000_000
    )

    b = %{
      "model" => "fixture-1",
      "state" => "text",
      "questions" => %{"q" => %{"type" => "noul", "instructions" => "Is this text?"}}
    }

    conn = call(token, :post, "/v1/systemone", b)
    assert json_response(conn, 429)["error"]["type"] == "budget_exhausted"
    assert get_resp_header(conn, "x-should-retry") == ["false"]
    reset = Budget.window_end("daily", now)
    assert get_resp_header(conn, "x-ixway-budget-reset") == [DateTime.to_iso8601(reset)]
    [retry_after] = get_resp_header(conn, "retry-after")
    assert_in_delta String.to_integer(retry_after), DateTime.diff(reset, now), 5
    refute_received {:system_one_call, _, _}
  end

  @tag :jev_live
  @tag timeout: 90_000
  test "authorized live typed API settles genuine Jev usage and retains unknown economics", ctx do
    assert is_binary(System.get_env("JEV_API_KEY"))

    p =
      Config.with_defaults(%{"provider" => "typesafe"})
      |> Map.merge(%{
        "api_enabled" => true,
        "api_key_ids" => [ctx.key.id],
        "timeout_ms" => 15_000
      })

    {:ok, _} = Settings.put(Config.setting(), %{"live" => p}, nil)
    {:ok, _} = Settings.put(Tariffs.setting(), %{}, nil)

    b = %{
      "model" => p["model"],
      "state" => "Two plus two is four.",
      "questions" => %{
        "correct" => %{
          "type" => "noul",
          "instructions" => "Is the arithmetic in the state correct?"
        }
      }
    }

    q = fetch_quote(ctx.token, b, %{"dialect" => "system_one"})
    assert q["cost"]["kind"] == "unknown"
    conn = call(ctx.token, :post, "/v1/systemone", b, [{"x-ixway-quote", q["token"]}])
    response = json_response(conn, 200)
    assert is_number(response["answers"]["correct"]["noul"])
    r = receipt(ctx.token, conn)
    assert r["usage_complete"]
    assert r["usage"]["input_tokens"] > 0
    assert r["cost"]["state"] == "unknown"

    IO.puts(
      "Public Jev evidence: " <> Jason.encode!(Map.take(r, ~w(route usage usage_complete cost)))
    )
  end

  defp configure_system_one(key, opts \\ []) do
    pid =
      start_supervised!(
        {Bandit,
         plug: {Ixway.SystemOneStub, [owner: self()] ++ opts}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    {:ok, _} =
      Settings.put(
        Config.setting(),
        %{
          "public" => %{
            "provider" => "endpoint",
            "base_url" => "http://127.0.0.1:#{port}",
            "model" => "fixture-1",
            "residency" => "local",
            "credential" => nil,
            "api_enabled" => true,
            "api_key_ids" => [key.id]
          }
        },
        nil
      )

    {:ok, _} =
      Settings.put(
        Tariffs.setting(),
        Map.put(
          Tariffs.all(),
          Tariffs.key(%{backend: "system_one:public", model: "fixture-1"}),
          tariff()
        ),
        nil
      )
  end
end
