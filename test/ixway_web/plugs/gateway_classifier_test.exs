defmodule IxwayWeb.Plugs.GatewayClassifierTest do
  @moduledoc """
  The classifier through the plug, against a stubbed judge.

  Modelled on `IxwayWeb.Plugs.GatewayIntentTest`'s `ixway/hinted` fixture,
  and it has to be: without ADR-0088's `requested_tier: :hint` the requested
  model's class is merged into the intent's constraints *before* the strategy
  ranks, so a frontier request reaches `rank/3` with the efficient tier
  already filtered out and no classifier can ever route down. The intent here
  is that fixture plus a `Classifier` strategy — `mode: :enforce` because
  `:hint` is legal only with it.

  `call: :blocking` rather than `:deferred`, so one request exercises the
  whole chain: the plug reads the body, the strategy builds the ask from it,
  the judge answers, the cache is written, and the decision records what
  happened. Consent is given by environment for the life of this module,
  which is also what lets the intent load at all.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Gateway.Routing.Classifier
  alias Ixway.Gateway.Routing.Classifier.{Cache, Document}
  alias Ixway.Gateway.Routing.Classifier.Client.Stub
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @efficient "llama-auto-small"
  @capable "claude-frontier-test"

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    tmp = Path.join(System.tmp_dir!(), "plug-classifier-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    prompt = Path.join(tmp, "prompt.md")
    card = Path.join(tmp, "card.md")
    File.write!(prompt, "forecast p_solve")
    File.write!(card, "the card")

    # Consent before the reload: `call: :blocking` refuses at intent load
    # while `routing.classifier.on_path` is false, which is decision 5's
    # boot half and is asserted in `Ixway.Gateway.Routing.ClassifierTest`.
    System.put_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH", "true")

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "intent-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: [@capable, "claude-capable-test"],
          priority: 10
        },
        %{
          id: "auto-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: [@efficient],
          priority: 20
        }
      ],
      intents: [
        %{
          name: "ixway/classified",
          capability: :standard,
          mode: :enforce,
          requested_tier: :hint,
          pin: false,
          # Efficient tier declared first, so declared order alone would
          # answer every request with it — a ranking that agreed with
          # declared order would prove nothing about the strategy.
          targets: [
            %{backend: "auto-stub", model: @efficient},
            %{backend: "intent-stub", model: @capable}
          ],
          strategy:
            {Classifier,
             [
               model: "judge-model",
               prompt_file: prompt,
               card_file: card,
               capable: :frontier,
               efficient: :standard,
               threshold: 0.5,
               call: :blocking,
               client: Stub
             ]}
        }
      ],
      declared_capabilities: [
        %{
          backend: "auto-stub",
          model: @efficient,
          class: :standard,
          capabilities: [:completion, :tools]
        },
        %{
          backend: "intent-stub",
          model: @capable,
          class: :frontier,
          capabilities: [:completion, :tools]
        },
        %{
          backend: "intent-stub",
          model: "claude-capable-test",
          class: :frontier,
          capabilities: [:completion, :tools]
        }
      ],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()
    Cache.reset()
    Stub.reset()

    on_exit(fn ->
      Observe.sync()
      Cache.reset()
      Stub.reset()
      Document.forget(prompt)
      Document.forget(card)
      File.rm_rf!(tmp)
      System.delete_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  test "a high forecast routes a frontier-named request down to the efficient tier" do
    Stub.configure(p_solve: 0.9, crux: "one-line change")
    {_key, token} = create_key!(%{default_intent: "ixway/classified"})
    session = "classified-down-#{System.unique_integer([:positive])}"

    conn = request(token, "claude-capable-test", session)

    assert conn.status == 200
    assert get_resp_header(conn, "x-ixway-resolved-model") == [@efficient]
    assert get_resp_header(conn, "x-ixway-resolution-reason") == ["strategy"]

    decision = recorded_decision(session)
    assert decision["reason"] == "strategy"
    assert decision["constraints"]["requested_tier"] == "hint"

    replay = decision["strategy"]["replay"]
    assert replay["strategy"] == "classifier"
    assert replay["verdict"] == "efficient"
    assert replay["decision_source"] == "blocking_forecast"
    assert replay["feature_values"]["p_solve"] == 0.9
    assert replay["feature_values"]["threshold"] == 0.5
    assert replay["feature_values"]["call"] == "blocking"
    assert replay["feature_values"]["model"] == "judge-model"
    assert replay["feature_values"]["crux"] == "one-line change"
    assert replay["feature_values"]["prompt_revision"] =~ "sha256:"
    assert replay["feature_values"]["card_revision"] =~ "sha256:"
    assert replay["fallback"] == nil
  end

  test "a low forecast routes the same request up to the capable tier" do
    Stub.configure(p_solve: 0.1, crux: "needs a hypothesis")
    {_key, token} = create_key!(%{default_intent: "ixway/classified"})
    session = "classified-up-#{System.unique_integer([:positive])}"

    conn = request(token, "claude-capable-test", session)

    assert conn.status == 200
    assert get_resp_header(conn, "x-ixway-resolved-model") == [@capable]
    assert get_resp_header(conn, "x-ixway-resolution-reason") == ["strategy"]

    replay = recorded_decision(session)["strategy"]["replay"]
    assert replay["verdict"] == "capable"
    assert replay["feature_values"]["p_solve"] == 0.1
  end

  test "a failing judge falls back to the requested tier and records the reason" do
    Stub.configure(result: {:error, :boom})
    {_key, token} = create_key!(%{default_intent: "ixway/classified"})
    session = "classified-fallback-#{System.unique_integer([:positive])}"

    conn = request(token, "claude-capable-test", session)

    assert conn.status == 200
    # The judge failed, so nothing decided the tier — and a tier lowered by
    # nobody is what ADR-0088's 2026-09-07 correction reinstates the floor
    # against. Declared order here is the efficient tier, and dispatching it
    # on a frontier request because the judge was down is the ADR-0083
    # downgrade with a waiver on top.
    assert get_resp_header(conn, "x-ixway-resolved-model") == [@capable]

    decision = recorded_decision(session)
    replay = decision["strategy"]["replay"]
    assert replay["verdict"] == nil
    # A tuple reason reaches the record inspected, the way every other
    # strategy's does — the same shape `External` records.
    assert replay["fallback"] == "{:client_error, :boom}"

    # And the constraints say the floor came back, naming the same reason, so
    # the record explains the tier rather than only the ranking.
    assert decision["constraints"]["floor_reinstated"] == "{:client_error, :boom}"
    assert decision["constraints"]["capability_source"] == "requested_model"

    assert [%{"reason" => "capability_class", "target" => %{"model" => @efficient}}] =
             decision["excluded"]
  end

  test "a routing-role key settles as ixway_routing and is never classified" do
    Stub.configure(p_solve: 0.9)

    {_key, token} =
      create_key!(%{role: "routing", default_intent: "ixway/classified"})

    session = "classified-role-#{System.unique_integer([:positive])}"

    conn = request(token, "claude-capable-test", session)

    assert conn.status == 200

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)

    # ADR-0089 decision 8: the judge's own spend is a ledger row like any
    # other, under its own class, so it nets before any saving is computed.
    assert row.request_class == "ixway_routing"

    # And decision 5's recursion guard: the judge call is a proxied request
    # too, and classifying it would ask the judge about the judge.
    replay = row.routing_decision["strategy"]["replay"]
    assert replay["fallback"] == ~s({:ixway_role_key, "routing"})
    assert replay["verdict"] == nil
  end

  test "a second request in the same session reads the verdict rather than re-asking" do
    Stub.configure(p_solve: 0.9, notify: self())
    {_key, token} = create_key!(%{default_intent: "ixway/classified"})
    session = "classified-cached-#{System.unique_integer([:positive])}"

    assert request(token, "claude-capable-test", session).status == 200
    assert_receive {:classifier_stub, _ask, _opts}

    assert request(token, "claude-capable-test", session).status == 200
    refute_receive {:classifier_stub, _ask, _opts}, 100
  end

  test "a private key's request never reaches the judge and ranks in declared order" do
    Stub.configure(p_solve: 0.9, notify: self())
    {_key, token} = create_key!(%{default_intent: "ixway/classified", privacy_mode: true})
    session = "classified-private-#{System.unique_integer([:positive])}"

    assert request(token, "claude-capable-test", session).status == 200
    refute_receive {:classifier_stub, _ask, _opts}, 100

    replay = recorded_decision(session)["strategy"]["replay"]
    assert replay["fallback"] == "privacy_mode"
    assert replay["verdict"] == nil
  end

  defp recorded_decision(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session).routing_decision
  end

  defp create_key!(attrs) do
    attrs = Map.put(attrs, :name, "classifier-key-#{System.unique_integer([:positive])}")
    {:ok, key, token} = Keys.create_key(attrs)
    {key, token}
  end

  defp request(token, model, session) do
    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 32,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "make the button blue"}]
      })

    conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("x-ixway-session-id", session)
    |> Gateway.call([])
  end
end
