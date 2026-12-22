defmodule IxwayWeb.Plugs.GatewayConditionalFallbackTest do
  use Ixway.DataCase, async: false
  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{Keys, Registry, Router}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Observe.Routing.Eval
  alias Ixway.SemanticCache
  alias IxwayWeb.Plugs.Gateway

  @primary %{backend: "fallback-primary", model: "primary"}
  @safety %{backend: "fallback-safety", model: "safety"}
  @capacity %{backend: "fallback-capacity", model: "capacity"}
  @profile "ixway/conditional-fallback"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    state = start_supervised!({Agent, fn -> %{responses: %{}, hits: []} end})

    plug = fn conn, _opts ->
      {:ok, raw, conn} = read_body(conn)
      request = Jason.decode!(raw)
      model = request["model"]

      {status, body} =
        Agent.get_and_update(state, fn state ->
          response = Map.get(state.responses, model, {200, happy(model)})
          {response, %{state | hits: state.hits ++ [request]}}
        end)

      content_type = if is_binary(body), do: "text/event-stream", else: "application/json"
      body = if is_binary(body), do: body, else: Jason.encode!(body)
      conn |> put_resp_content_type(content_type) |> send_resp(status, body)
    end

    server = start_supervised!({Bandit, plug: plug, port: 0, ip: :loopback})
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    targets = [@primary, @safety, @capacity]

    config = [
      backends:
        Enum.map(targets, fn target ->
          %{
            id: target.backend,
            models: [target.model],
            dialect: :anthropic,
            engine: :cloud,
            base_url: "http://127.0.0.1:#{port}",
            auth: :none
          }
        end),
      declared_capabilities:
        Enum.map(targets, fn target ->
          Map.merge(target, %{class: :standard, capabilities: [:completion, :tools]})
        end),
      intents: [
        %{
          name: @profile,
          capability: :standard,
          targets: targets,
          fallbacks: %{safety: @safety, capacity: @capacity},
          mode: :enforce
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    ]

    Application.put_env(:ixway, Ixway.Gateway, config)
    Registry.reload()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "conditional-fallback"})
    %{state: state, token: token, config: config}
  end

  defp happy(model) do
    %{
      "id" => "msg-test",
      "type" => "message",
      "role" => "assistant",
      "model" => model,
      "content" => [%{"type" => "text", "text" => "hello"}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 2}
    }
  end

  defp respond(ctx, model, status, body) do
    Agent.update(ctx.state, &put_in(&1, [:responses, model], {status, body}))
  end

  defp hits(ctx), do: Agent.get(ctx.state, &Enum.map(&1.hits, fn request -> request["model"] end))

  defp proxy(ctx, headers \\ [], stream \\ false) do
    raw =
      Jason.encode!(%{
        "model" => @profile,
        "max_tokens" => 16,
        "stream" => stream,
        "messages" => [%{"role" => "user", "content" => "ordinary request"}]
      })

    conn =
      conn(:post, "/v1/messages", raw)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", ctx.token)

    response =
      Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
      |> Gateway.call([])

    Observe.sync()
    request_id = response.private.ixway_request_id
    row = Repo.one!(from r in RequestRecord, where: r.id == ^request_id)
    {response, row}
  end

  test "reserved models cannot win ordinary routing or enter its strategy", ctx do
    assert {:ok, decision} = Router.route(@profile, session_id: Ecto.UUID.generate())
    assert decision.selected == @primary
    assert decision.strategy.ranked == [@primary]
    assert decision.candidates == [@primary, @safety, @capacity]
    assert {conn, _row} = proxy(ctx)
    assert conn.status == 200
    assert hits(ctx) == ["primary"]
    assert {:ok, window} = Eval.load(intent: @profile)
    assert [replayed] = Eval.replay(window)
    assert replayed.pool == [@primary]
  end

  test "a policy error selects the safety fallback and does not cool a healthy provider", ctx do
    respond(ctx, "primary", 403, %{
      "error" => %{"code" => "cyber_policy", "message" => "Rejected"}
    })

    {conn, row} = proxy(ctx)
    assert conn.status == 200
    assert hits(ctx) == ["primary", "safety"]
    assert row.resolved_model == "safety"

    assert [%{"trigger" => "safety", "target" => %{"model" => "safety"}}] =
             row.routing_decision["feature_values"]["fallback_activations"]

    refute Registry.cooled_down?(@primary.backend)

    assert Agent.get(ctx.state, fn state -> Enum.map(state.hits, & &1["messages"]) end)
           |> Enum.uniq()
           |> length() == 1
  end

  test "a buffered 200 refusal is detected and its extra usage is not silently priced as zero",
       ctx do
    refusal = %{happy("primary") | "stop_reason" => "refusal"}
    respond(ctx, "primary", 200, refusal)
    {conn, row} = proxy(ctx)
    assert conn.status == 200
    assert hits(ctx) == ["primary", "safety"]
    assert row.unpriced
    assert row.cost_usd == nil
    assert row.cost_basis == "fallback_attempts_unallocated"

    assert [%{"target" => %{"model" => "primary"}, "usage" => %{"input_tokens" => 10}}] =
             row.routing_decision["feature_values"]["refusal_attempts"]

    assert row.usage["usage_complete"] == false
  end

  test "a fallback cache hit preserves the primary refusal and its usage", ctx do
    enable_cache()
    respond(ctx, "primary", 200, %{happy("primary") | "stop_reason" => "refusal"})
    assert {first, _row} = proxy(ctx)
    assert first.status == 200
    SemanticCache.sync()
    Agent.update(ctx.state, &%{&1 | hits: []})

    {cached, row} = proxy(ctx)
    assert get_resp_header(cached, "x-ixway-semantic-cache") == ["hit"]
    assert hits(ctx) == ["primary"]

    assert Enum.map(row.routing_decision["attempts"], & &1["outcome"]["kind"]) == [
             "provider_refusal",
             "semantic_cache"
           ]

    assert row.cost_basis == "fallback_attempts_unallocated"
    assert row.usage["usage_complete"] == false
  end

  test "structured refusals are not cached even without a safety fallback", ctx do
    enable_cache()
    [intent] = ctx.config[:intents]

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(ctx.config, :intents, [%{intent | fallbacks: %{}}])
    )

    Registry.reload()
    respond(ctx, "primary", 200, %{happy("primary") | "stop_reason" => "refusal"})
    assert {first, _} = proxy(ctx)
    assert first.status == 200
    SemanticCache.sync()
    assert :ets.info(SemanticCache.Entries, :size) == 0
    assert {second, _} = proxy(ctx)
    assert second.status == 200
    assert hits(ctx) == ["primary", "primary"]

    respond(ctx, "primary", 200, happy("primary"))
    assert {success, _} = proxy(ctx)
    assert success.status == 200
    SemanticCache.sync()
    assert :ets.info(SemanticCache.Entries, :size) > 0
  end

  defp enable_cache do
    original = Application.get_env(:ixway, SemanticCache)

    Application.put_env(
      :ixway,
      SemanticCache,
      Keyword.merge(original || [],
        enabled: true,
        version: "fallback-cache-test",
        embedder: nil,
        evidence_override: true
      )
    )

    SemanticCache.reset()

    on_exit(fn ->
      Application.put_env(:ixway, SemanticCache, original)
      SemanticCache.reset()
    end)
  end

  test "overload chooses the availability fallback, never the safety reserve", ctx do
    respond(ctx, "primary", 529, %{
      "error" => %{"type" => "overloaded_error", "message" => "Busy"}
    })

    {conn, row} = proxy(ctx)
    assert conn.status == 200
    assert hits(ctx) == ["primary", "capacity"]
    assert row.resolved_model == "capacity"
  end

  test "an unavailable model uses the availability reserve without cooling its backend", ctx do
    respond(ctx, "primary", 404, %{
      "error" => %{"type" => "not_found_error", "message" => "Model not pulled"}
    })

    {conn, row} = proxy(ctx)
    assert conn.status == 200
    assert hits(ctx) == ["primary", "capacity"]
    assert row.resolved_model == "capacity"
    refute Registry.cooled_down?(@primary.backend)
  end

  test "a provider authentication failure is returned unchanged", ctx do
    refusal = %{"error" => %{"type" => "permission_error", "message" => "Invalid account"}}
    respond(ctx, "primary", 403, refusal)
    {conn, row} = proxy(ctx)
    assert conn.status == 403
    assert Jason.decode!(conn.resp_body) == refusal
    assert hits(ctx) == ["primary"]
    refute row.routing_decision["feature_values"]["fallback_activations"]
  end

  test "a money-budgeted key keeps a potentially billed 200 refusal within one generation", ctx do
    {:ok, _, token} =
      Keys.create_key(%{
        name: "budgeted-refusal",
        budget_usd: Decimal.new("5"),
        budget_window: "daily"
      })

    respond(ctx, "primary", 200, %{happy("primary") | "stop_reason" => "refusal"})
    {conn, row} = proxy(%{ctx | token: token})
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["stop_reason"] == "refusal"
    assert hits(ctx) == ["primary"]
    refute row.routing_decision["feature_values"]["fallback_activations"]
    refute row.routing_decision["feature_values"]["refusal_attempts"]
  end

  test "fallback errors cannot recurse into a retry loop", ctx do
    refusal = %{"error" => %{"code" => "content_policy_violation"}}
    respond(ctx, "primary", 400, refusal)
    respond(ctx, "safety", 400, refusal)
    {conn, _row} = proxy(ctx)
    assert conn.status == 400
    assert hits(ctx) == ["primary", "safety"]
    assert Jason.decode!(conn.resp_body) == refusal
  end

  test "a shared fallback is tried once across different triggers", ctx do
    [intent] = ctx.config[:intents]

    intent = %{
      intent
      | fallbacks: %{safety: @safety, capacity: @safety},
        targets: [@primary, @safety]
    }

    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(ctx.config, :intents, [intent]))
    Registry.reload()
    respond(ctx, "primary", 403, %{"error" => %{"code" => "cyber_policy"}})
    respond(ctx, "safety", 503, %{"error" => %{"type" => "overloaded_error"}})
    {conn, _row} = proxy(ctx)
    assert conn.status == 503
    assert hits(ctx) == ["primary", "safety"]
  end

  test "hard quality constraints can exclude a configured fallback", ctx do
    caps =
      Enum.map(ctx.config[:declared_capabilities], fn cap ->
        if cap.backend == @safety.backend, do: %{cap | class: :light}, else: cap
      end)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(ctx.config, :declared_capabilities, caps)
    )

    Registry.reload()
    respond(ctx, "primary", 403, %{"error" => %{"code" => "cyber_policy"}})
    {conn, row} = proxy(ctx)
    assert conn.status == 403
    assert hits(ctx) == ["primary"]

    assert Enum.any?(
             row.routing_decision["excluded"],
             &(&1["target"]["model"] == "safety" and &1["reason"] == "capability_class")
           )
  end

  test "without opt in a safety refusal never tries another ordinary candidate", ctx do
    [intent] = ctx.config[:intents]
    intent = %{intent | fallbacks: %{}}
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(ctx.config, :intents, [intent]))
    Registry.reload()
    respond(ctx, "primary", 403, %{"error" => %{"code" => "cyber_policy"}})
    {conn, _row} = proxy(ctx)
    assert conn.status == 403
    assert hits(ctx) == ["primary"]
  end

  test "a refusal stop reason after streamed content never replays the request", ctx do
    raw =
      "event: message_start\ndata: " <>
        Jason.encode!(%{"type" => "message_start", "message" => happy("primary")}) <>
        "\n\n" <>
        ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"refusal"},"usage":{"output_tokens":2}}\n\n) <>
        ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)

    respond(ctx, "primary", 200, raw)
    {conn, _row} = proxy(ctx, [], true)
    assert conn.status == 200
    assert hits(ctx) == ["primary"]
    assert conn.resp_body == raw
  end
end
