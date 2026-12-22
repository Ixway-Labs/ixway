defmodule IxwayWeb.Plugs.GatewayRefusalTest do
  @moduledoc """
  What a client is told, and what is recorded, when the gateway refuses a
  request by policy: a key's budget, its per-minute limits, a missing or
  unrecognised key, and a gateway with nothing configured to serve.
  """

  # Application env, the registry/key/budget/pricing ETS tables, the metrics
  # registry and the single chain writer are all global.
  use Ixway.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Budget, Keys, RateLimit, Registry}
  alias Ixway.Metrics
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing.Table
  alias IxwayWeb.Plugs.Gateway

  @model "claude-refusal-test"
  @past ~U[2026-01-01 00:00:00Z]

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp configure!(backends) do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)
  end

  defp stub_backend! do
    configure!([
      %{
        id: "stub",
        dialect: :anthropic,
        engine: :ollama,
        base_url: StubProvider.start(),
        auth: :none,
        models: [@model],
        priority: 10
      }
    ])
  end

  # 64 output tokens at $9,375 per million is exactly $0.60, and input is
  # free, so a request's worst case does not depend on its byte length.
  defp price_worst_case_at_sixty_cents! do
    {:ok, _n} =
      Table.put_rows(
        for {usage_type, rate} <- [{"input", 0}, {"output", 9375}, {"cache_read", 0}] do
          %{
            pattern: @model,
            usage_type: usage_type,
            usd_per_million: rate,
            effective_from: @past,
            provenance: "catalog",
            source_ref: "test"
          }
        end
      )

    :ok
  end

  defp create_key!(attrs) do
    {:ok, key, token} =
      Keys.create_key(Map.merge(%{name: "refusal-#{System.unique_integer([:positive])}"}, attrs))

    {key, token}
  end

  defp body(opts \\ []) do
    Jason.encode!(%{
      "model" => @model,
      "max_tokens" => 64,
      "stream" => Keyword.get(opts, :stream, false),
      "messages" => [%{"role" => "user", "content" => "hi"}]
    })
  end

  defp post(path, headers, payload \\ body()) do
    conn =
      conn(:post, path, payload)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("anthropic-version", "2023-06-01")

    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> Gateway.call([])
  end

  defp message(conn), do: Jason.decode!(conn.resp_body)["error"]["message"]

  defp gemini_body,
    do: Jason.encode!(%{"contents" => [%{"role" => "user", "parts" => [%{"text" => "hi"}]}]})

  # Every gateway 429 carries retry-after; a budget's is the window's reset.
  defp assert_retry_after_is_the_reset(conn) do
    [retry_after] = get_resp_header(conn, "retry-after")
    expected = DateTime.diff(Budget.window_end("daily", DateTime.utc_now()), DateTime.utc_now())
    assert_in_delta String.to_integer(retry_after), expected, 5
  end

  defp refusals(reason) do
    Enum.find_value(Metrics.snapshot(), 0, fn series ->
      series.name == "ixway_gateway_refusals_total" and series.labels == [reason: reason] and
        series.value
    end)
  end

  defp rows_for(key) do
    Observe.sync()

    Repo.all(
      from r in RequestRecord, where: r.virtual_key_id == ^key.id, order_by: r.requested_at
    )
  end

  defp tomorrow_iso do
    "daily" |> Budget.window_end(DateTime.utc_now()) |> DateTime.to_iso8601()
  end

  describe "a budget refusal" do
    setup do
      stub_backend!()
      price_worst_case_at_sixty_cents!()
      {key, token} = create_key!(%{budget_usd: "1.00", budget_window: "daily"})
      %{key: key, token: token, window: Budget.window_key("daily", DateTime.utc_now())}
    end

    test "with room left but a larger worst case says it would exceed, and when it resets", %{
      key: key,
      token: token,
      window: window
    } do
      Budget.record_spend(key.id, window, 500_000)

      conn = post("/v1/messages", [{"x-api-key", token}])

      # Anthropic's own spend-cap answer: a 429 rate_limit_error that its SDK
      # is told not to retry, with the reset as retry-after.
      assert conn.status == 429
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "rate_limit_error"
      assert get_resp_header(conn, "x-should-retry") == ["false"]
      assert_retry_after_is_the_reset(conn)

      text = message(conn)
      assert text =~ ~s(Key "#{key.name}" is at $0.50 of its $1.00 daily budget)
      assert text =~ "this request's worst case ($0.60, priced at its full output-token cap)"
      assert text =~ "would exceed it"
      refute text =~ "has reached"

      assert get_resp_header(conn, "x-ixway-budget-reset") == [tomorrow_iso()]

      assert text =~
               Calendar.strftime(
                 Budget.window_end("daily", DateTime.utc_now()),
                 "%Y-%m-%d 00:00 UTC"
               )
    end

    test "at its limit says it has reached the budget", %{key: key, token: token, window: window} do
      Budget.record_spend(key.id, window, 1_000_000)

      conn = post("/v1/messages", [{"x-api-key", token}])

      assert conn.status == 429
      text = message(conn)
      assert text =~ ~s(Key "#{key.name}" has reached its $1.00 daily budget (resets )
      assert text =~ "Ask your ixway operator to raise the budget."
      assert get_resp_header(conn, "x-ixway-budget-reset") == [tomorrow_iso()]
    end

    test "reads as OpenAI's insufficient_quota in the OpenAI dialect's own error shape", %{
      key: key,
      token: token,
      window: window
    } do
      Budget.record_spend(key.id, window, 1_000_000)

      conn = post("/v1/chat/completions", [{"authorization", "Bearer " <> token}])

      assert conn.status == 429
      error = Jason.decode!(conn.resp_body)["error"]
      assert error["type"] == "insufficient_quota"
      assert error["code"] == "insufficient_quota"
      assert Map.has_key?(error, "param")
      assert error["message"] =~ "has reached its $1.00 daily budget"
      assert get_resp_header(conn, "x-ixway-budget-reset") == [tomorrow_iso()]
      assert get_resp_header(conn, "x-should-retry") == ["false"]
      assert_retry_after_is_the_reset(conn)
    end

    test "reads as RESOURCE_EXHAUSTED in the Gemini dialect", %{
      key: key,
      token: token,
      window: window
    } do
      Budget.record_spend(key.id, window, 1_000_000)

      conn =
        post(
          "/v1beta/models/#{@model}:generateContent",
          [{"x-goog-api-key", token}],
          gemini_body()
        )

      assert conn.status == 429
      error = Jason.decode!(conn.resp_body)["error"]
      assert error["status"] == "RESOURCE_EXHAUSTED"
      assert error["code"] == 429
      assert error["message"] =~ "has reached its $1.00 daily budget"
      assert get_resp_header(conn, "x-should-retry") == ["false"]
      assert_retry_after_is_the_reset(conn)
    end

    test "is recorded against the key with the model it asked for, and counted", %{
      key: key,
      token: token,
      window: window
    } do
      Budget.record_spend(key.id, window, 1_000_000)
      before = refusals("budget")

      conn = post("/v1/messages", [{"x-api-key", token}])
      assert conn.status == 429

      assert [row] = rows_for(key)
      assert row.status == "gateway_error"
      assert row.http_status == 429
      assert row.requested_model == @model
      assert row.error["type"] == "rate_limit_error"
      assert row.error["dimension"] == "budget"
      assert row.error["cause"] == "reached"
      assert row.error["key"] == key.name
      assert row.error["resets_at"] == tomorrow_iso()
      assert row.error["message"] == message(conn)

      assert refusals("budget") == before + 1
    end
  end

  describe "a rate refusal" do
    setup do
      stub_backend!()
      {key, token} = create_key!(%{rpm_limit: 1})
      %{key: key, token: token}
    end

    test "names the key's limit, records the refusal without reading its model, and is counted",
         %{
           key: key,
           token: token
         } do
      assert post("/v1/messages", [{"x-api-key", token}]).status == 200
      before = refusals("rpm")

      conn = post("/v1/messages", [{"x-api-key", token}])

      assert conn.status == 429
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "rate_limit_error"
      assert [retry_after] = get_resp_header(conn, "retry-after")

      assert message(conn) ==
               ~s(Key "#{key.name}" has used its limit of 1 request per minute for this UTC minute. ) <>
                 "Retry in #{retry_after}s, when the next minute starts."

      assert [_served, refused] = rows_for(key)
      assert refused.status == "gateway_error"
      assert refused.http_status == 429
      assert is_nil(refused.requested_model)
      assert refused.error["dimension"] == "rpm"
      assert refused.error["limit"] == 1

      assert refusals("rpm") == before + 1
    end
  end

  test "an exhausted key refuses invalid bodies before decoding and bounds diagnostic writes" do
    stub_backend!()
    {key, token} = create_key!(%{rpm_limit: 1})
    RateLimit.apply_delta(:rpm, key.id, RateLimit.window_key(DateTime.utc_now()), 1)
    before = refusals("rpm")

    for _ <- 1..32 do
      response = post("/v1/messages", [{"x-api-key", token}], "not JSON")
      assert response.status == 429
      assert get_resp_header(response, "retry-after") != []
    end

    assert [row] = rows_for(key)
    assert row.error["dimension"] == "rpm"
    assert is_nil(row.requested_model)
    assert refusals("rpm") == before + 32
  end

  test "large cached contexts continue within TPM for JSON and streamed responses" do
    stub_backend!()

    for stream <- [false, true] do
      {key, token} = create_key!(%{tpm_limit: 1_200})

      payload =
        body(stream: stream)
        |> Jason.decode!()
        |> Map.put("messages", [%{"role" => "user", "content" => String.duplicate("x", 500_000)}])
        |> Jason.encode!()

      for _ <- 1..2 do
        assert post("/v1/messages", [{"x-api-key", token}], payload).status == 200
        Observe.sync()
      end

      rows = rows_for(key)
      assert length(rows) == 2
      assert Enum.all?(rows, &(&1.usage["cache_read_tokens"] == 1_800))

      for {window, requests} <- Enum.group_by(rows, &RateLimit.window_key(&1.requested_at)) do
        assert RateLimit.counters(key.id, window).tpm == length(requests) * (472 + 89)
      end
    end
  end

  describe "an authentication refusal" do
    setup do
      stub_backend!()
      :ok
    end

    test "tells a client that sent no key which headers carry one" do
      conn = post("/v1/messages", [])

      assert conn.status == 401
      error = Jason.decode!(conn.resp_body)["error"]
      assert error["type"] == "authentication_error"
      assert error["message"] =~ "No ixway key presented"
      assert error["message"] =~ "x-ixway-key"
      assert error["message"] =~ "x-api-key"
      assert error["message"] =~ "Authorization: Bearer"
    end

    test "tells a client whose key does not authenticate that it is not recognised" do
      conn = post("/v1/messages", [{"x-api-key", "ixk_bogus"}])

      assert conn.status == 401
      error = Jason.decode!(conn.resp_body)["error"]
      assert error["type"] == "authentication_error"
      assert error["message"] =~ "Key not recognised"
      refute error["message"] =~ "No ixway key presented"
    end

    test "is counted and never written to the ledger" do
      before = refusals("auth")
      Observe.sync()
      rows_before = Repo.aggregate(RequestRecord, :count)

      assert post("/v1/messages", []).status == 401
      assert post("/v1/messages", [{"x-api-key", "ixk_bogus"}]).status == 401

      models = Gateway.call(conn(:get, "/v1/models"), [])
      assert models.status == 401
      assert Jason.decode!(models.resp_body)["error"]["message"] =~ "No ixway key presented"

      Observe.sync()
      assert Repo.aggregate(RequestRecord, :count) == rows_before
      assert refusals("auth") == before + 3
    end
  end

  describe "an unserved model" do
    test "on a gateway with no backends says so and points at the dashboard" do
      configure!([])
      {_key, token} = create_key!(%{})

      conn = post("/v1/messages", [{"x-api-key", token}])

      assert conn.status == 404
      error = Jason.decode!(conn.resp_body)["error"]
      assert error["type"] == "not_found_error"
      assert error["message"] =~ "no backends configured"
      assert error["message"] =~ "Gateway › Providers & Models"
    end

    test "on a configured gateway still reads as a model the gateway does not serve" do
      stub_backend!()
      {_key, token} = create_key!(%{})

      conn = post("/v1/messages", [{"x-api-key", token}], Jason.encode!(%{"model" => "nope"}))

      assert conn.status == 404
      refute message(conn) =~ "no backends configured"
      assert message(conn) =~ "No backend, alias or routing profile on this gateway serves model"
    end
  end
end
