defmodule Ixway.Bench.RigTest do
  # Not async: the shaped-lane coverage tests below drive `Ixway.Shape` the
  # way the lane does, which means the shaping environment, the
  # `Ixway.Shape` application env, the node-global verdict memo
  # (`Ixway.Shape.Cache`), the session arms and the originals store — all
  # process-global.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Bench.{Profile, Regression, Rig, Switchyard}
  alias Ixway.Bench.Regression.RouterStall
  alias Ixway.Dialect.Json
  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.{Key, KeyCache, Keys}
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Router
  alias Ixway.Gateway.Routing.{Classifier, External}
  alias Ixway.Gateway.Routing.External.{Client, TargetKey}
  alias Ixway.Gateway.Routing.Stage
  alias Ixway.Observe.Pipeline.Producer
  alias Ixway.Shape
  alias Ixway.Shape.{Cache, Classify, Marker, Originals, Sessions, Splicer}
  alias Ixway.Shape.Families.Extractive
  alias Ixway.ShapingSettings

  @consent "IXWAY_ROUTING_CLASSIFIER_ON_PATH"

  # Every `Rig.gateway_config/2` in this file now carries the classified
  # intent, and `call: :blocking` is refused at intent load while
  # `routing.classifier.on_path` is false (ADR-0089 decision 5). So every
  # setup below that reloads the registry needs the consent armed — exactly
  # what `Rig.start!/2` does before its own reload. The one test that wants
  # it *unset* deletes it for the duration and is the loud-failure assertion
  # this file owes the lane.
  setup do
    prior = System.get_env(@consent)
    System.put_env(@consent, "true")

    on_exit(fn ->
      case prior do
        nil -> System.delete_env(@consent)
        value -> System.put_env(@consent, value)
      end
    end)

    :ok
  end

  describe "start_keepalive/1 and stop_keepalive/1" do
    test "stop_keepalive/1 terminates the process stop_keepalive started, without waiting for a tick" do
      # Bench keys are separately managed, unsaved local credentials with a
      # sixty-second lease. Keepalive renews them every ten seconds. This test
      # covers the process lifecycle, not the interval, so it must not sleep
      # out a real tick to pass.
      key = %Key{
        id: Ecto.UUID.generate(),
        name: "keepalive-test",
        key_hash: "irrelevant-hash",
        status: "active",
        raw_capture: false
      }

      pid = Rig.start_keepalive(key)
      ref = Process.monitor(pid)

      Rig.stop_keepalive(pid)

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end
  end

  test "stop restores the observation handler and configuration without refreshing a rolled-back routing key" do
    owner = Sandbox.start_owner!(Ixway.Repo, shared: true)

    {prior_key, prior_token} =
      try do
        {:ok, key, token} =
          Keys.create_key(%{name: "bench-prior-routing", role: "routing"})

        assert {:ok, ^key} = Keys.key_for_role("routing")
        KeyCache.await_idle()
        {key, token}
      after
        Sandbox.stop_owner(owner)
      end

    prior_gateway = Application.get_env(:ixway, Ixway.Gateway)
    prior_external = Application.get_env(:ixway, External)
    prior_classifier = Application.get_env(:ixway, Classifier)
    prior_shape = System.get_env("IXWAY_SHAPING")
    rig = Rig.start!(nil, nil)

    on_exit(fn -> Rig.stop!(nil, rig.keepalive) end)

    assert {:ok, %{id: routing_id}} = Keys.key_for_role("routing")
    assert routing_id == rig.routing_key_id

    ExUnit.CaptureLog.capture_log(fn ->
      # There is deliberately no sandbox checkout here, as in the original
      # ExUnit on-exit failure. Reconciliation may fail; it cannot renew the
      # rolled-back key or interrupt local state restoration.
      assert :ok = Rig.stop!(nil, rig.keepalive)
      KeyCache.await_idle()

      # A second cleanup must not invalidate the previous role or start
      # another database refresh after the first teardown has completed.
      {epoch, _} = KeyCache.snapshot_ticket()
      assert :ok = Rig.stop!(nil, rig.keepalive)
      KeyCache.await_idle()
      assert {^epoch, _} = KeyCache.snapshot_ticket()
    end)

    assert :error = Keys.authenticate(prior_token)
    assert :error = Keys.authenticate(rig.token)
    assert :error = Keys.key_for_role("routing")
    assert Application.get_env(:ixway, Ixway.Gateway) == prior_gateway
    assert Application.get_env(:ixway, External) == prior_external
    assert Application.get_env(:ixway, Classifier) == prior_classifier
    assert System.get_env("IXWAY_SHAPING") == prior_shape

    assert Enum.any?(:telemetry.list_handlers(Ixway.Observe.event()), fn handler ->
             handler.id == Producer.telemetry_handler_id()
           end)

    refute :ets.member(Keys.table(), prior_key.key_hash)
  end

  describe "shaped_body!/0" do
    test "is the heavy fixture turn with only the model spliced to the bench model" do
      %{bytes: bytes, fixture: fixture} = Rig.shaped_body!()
      original = File.read!(fixture)

      assert Jason.decode!(bytes)["model"] == Rig.model()

      # One splice, nothing re-encoded: the fixture's bytes differ from the
      # bench body only by the model value, so the shaper (when it exists) is
      # measured against a wire-shaped body and not a Jason-canonical one.
      {:ok, restored} =
        Json.replace_top_level_string(bytes, "model", Jason.decode!(original)["model"])

      assert restored == original
    end

    test "carries tool_result blocks past Headroom's 512-byte floor — there is something to shape" do
      %{bytes: bytes, tool_result_blocks: blocks} = Rig.shaped_body!()

      over_floor =
        bytes
        |> Jason.decode!()
        |> Map.fetch!("messages")
        |> Enum.flat_map(fn
          %{"content" => content} when is_list(content) -> content
          _message -> []
        end)
        |> Enum.count(fn
          %{"type" => "tool_result", "content" => content} ->
            byte_size(Jason.encode!(content)) >= 512

          _block ->
            false
        end)

      assert blocks >= 5
      assert over_floor >= 5
      assert byte_size(bytes) > 300_000
    end
  end

  describe "shaped_headers/1" do
    test "asks for shaping by policy and asserts a session id, on top of the passthrough headers" do
      headers = Rig.shaped_headers("ixk_test")

      assert Rig.gateway_headers("ixk_test") -- headers == []
      assert {"x-ixway-policy", Rig.shaped_policy()} in headers
      # A generated-id session is always passthrough under the shaping
      # rules, so the shaped arm has to assert one.
      assert {"x-ixway-session-id", id} = List.keyfind(headers, "x-ixway-session-id", 0)
      assert id != ""
    end
  end

  describe "what the routed bench lane actually covers" do
    # The lane's own gateway configuration, installed exactly as a run
    # installs it. Every assertion below is about the thing the
    # `routed_ttft_added_p50_ms` ceiling claims to measure: an `auto` intent
    # whose two tiers both survive the capability filter, whose strategy runs
    # over the fixture's real tool-result history, and whose enforced ranking
    # is what the request dispatched. A lane that had quietly lost any one of
    # those would still fill the table with numbers — that is the
    # under-measurement this describe block exists to catch.
    setup do
      original = Application.get_env(:ixway, Ixway.Gateway, []) || []

      # A URL nothing dials: every assertion here reads the registry and the
      # router, and neither opens a socket.
      Application.put_env(:ixway, Ixway.Gateway, Rig.gateway_config("http://127.0.0.1:1", nil))
      Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Registry.reload()
      end)

      :ok
    end

    test "routed_body!/0 is the heavy fixture turn addressed to the intent, one key changed" do
      %{bytes: bytes, fixture: fixture} = Rig.routed_body!()
      original = File.read!(fixture)

      assert Jason.decode!(bytes)["model"] == Rig.routed_intent()
      assert byte_size(bytes) > 300_000

      # One splice and nothing re-encoded, like the shaped body: the router
      # and the strategy read a wire-shaped body, not a Jason-canonical one.
      {:ok, restored} =
        Json.replace_top_level_string(bytes, "model", Jason.decode!(original)["model"])

      assert restored == original
    end

    test "both routed arms opt out of shaping, so this ceiling never absorbs a fold" do
      routed = Rig.routed_headers("ixk_test")
      unrouted = Rig.unrouted_headers("ixk_test")

      assert Rig.gateway_headers("ixk_test") -- routed == []
      assert {"x-ixway-policy", Rig.routed_policy()} in routed
      assert {"x-ixway-policy", Rig.routed_policy()} in unrouted
      assert Rig.routed_policy_map().shape == false

      # The rig arms shaping process-wide and this fixture's metadata names a
      # session, so without the opt-out both arms would land on the shaping
      # arm — and `routed_ttft_added_p50_ms` would be a second, worse-named
      # copy of `shaped_ttft_added_p50_ms`.
      assert List.keyfind(routed, "x-ixway-session-id", 0) !=
               List.keyfind(unrouted, "x-ixway-session-id", 0)
    end

    test "the lane's intent enforces a Stage ranking over two tiers, with the pin off" do
      {:ok, intent} = Registry.intent(Rig.routed_intent())

      assert {Stage, opts} = intent.strategy
      assert opts[:capable] == :frontier
      assert opts[:efficient] == :standard
      assert opts[:confidence_threshold] == 0.5

      # Shadow would record a ranking and dispatch declared order, and a
      # pinned session would run the scorer once and then measure a pin.
      assert intent.mode == :enforce
      refute intent.pin
      assert length(intent.targets) == 2
    end

    test "routed_decision!/0 reports a Stage ranking that ran and was dispatched" do
      decision = Rig.routed_decision!()

      # The strategy's own replay, not `Ixway.Gateway.Router`'s fallback
      # shape — which is what a raise, a non-permutation or a decline would
      # have left here.
      assert decision.strategy == "stage"
      assert decision.version == Stage.version()
      assert decision.fallback == nil

      # And it ran over the fixture's real tool-result history rather than an
      # empty body: six results is what cc-2.1.332-content-bridge/015 carries.
      assert decision.tool_results_seen == 6

      # Both tiers survived the capability filter. A pool collapsed to one
      # side ranks nothing and still produces a full table.
      assert decision.capable_candidates == 1
      assert decision.efficient_candidates == 1

      # Enforce actually enforced. The capable tier is declared first and
      # this fixture verdicts `:efficient`, so the SELECTED TARGET is the
      # assertion that separates a lane that ranks from one that passes
      # through: declared order would have dispatched `bench-frontier`.
      # `reason: :strategy` is checked too but is not the discriminator —
      # the router records it on every enforced decision, including one
      # ranked back onto declared order (ADR-0081 decision 4).
      assert decision.verdict == :efficient
      assert decision.mode == :enforce
      assert decision.agrees
      assert decision.reason == :strategy
      assert decision.selected == "bench-standard/claude-bench-standard"

      refute decision.selected == "bench-frontier/claude-bench-frontier",
             "the routed lane dispatched the declared head — the ranking is not being enforced"
    end

    test "the --regression router_stall seed swaps the strategy module and nothing else" do
      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Rig.gateway_config("http://127.0.0.1:1", :router_stall)
      )

      Registry.reload()

      {:ok, intent} = Registry.intent(Rig.routed_intent())

      assert {RouterStall, opts} = intent.strategy
      assert opts[:capable] == :frontier
      assert intent.mode == :enforce
      refute intent.pin

      # It is a strategy and not a stub: it stalls and then ranks exactly as
      # Stage would, so a seeded run measures the shipped ranking plus the
      # stall rather than some other ranking whose red run would prove
      # nothing about this gate.
      decision = Rig.routed_decision!()

      assert decision.strategy == "stage"
      assert decision.verdict == :efficient
      assert decision.reason == :strategy
      assert RouterStall.stall_ms() > 0
    end
  end

  describe "what the routed_external bench lane actually covers" do
    # The `routed_external_*` lane (ADR-0082 decision 7) is the only lane in
    # this file whose strategy leaves the VM, and that is exactly what makes
    # it the easiest to under-measure: an unset `base_url`, a refused
    # connection, a body the codec rejects, or a target key matching no
    # candidate all come back as a well-formed declared-order fallback, and
    # `mix bench.overhead` prints a full table either way. So these tests
    # start the same stub Switchyard a run starts, point the real
    # `Client.HTTP` at it, and assert the two things a fallback could not
    # produce: the stub was called, and the enforced ranking moved the
    # dispatched head off declared order.
    setup do
      original_gateway = Application.get_env(:ixway, Ixway.Gateway, []) || []
      original_external = Application.get_env(:ixway, External)

      # 1ms rather than the lane's 2ms: nothing here is a stopwatch, and a
      # test paying the bench's latency budget on every decision buys
      # nothing.
      {_pid, switchyard_url} = Rig.start_switchyard!(1)

      # The gateway's own backends point at a URL nothing dials — every
      # assertion below reads the registry and the router and never
      # dispatches. The External client's base_url is the one URL that IS
      # dialed, because dialing it is the thing under test.
      Application.put_env(:ixway, Ixway.Gateway, Rig.gateway_config("http://127.0.0.1:1", nil))

      Application.put_env(
        :ixway,
        External,
        Keyword.put(original_external || [], :base_url, switchyard_url)
      )

      Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original_gateway)

        case original_external do
          nil -> Application.delete_env(:ixway, External)
          prior -> Application.put_env(:ixway, External, prior)
        end

        Registry.reload()
      end)

      :ok
    end

    test "routed_external_body!/0 is the heavy fixture turn addressed to the External intent" do
      %{bytes: bytes, fixture: fixture} = Rig.routed_external_body!()
      original = File.read!(fixture)

      assert Jason.decode!(bytes)["model"] == Rig.routed_external_intent()
      assert byte_size(bytes) > 300_000

      {:ok, restored} =
        Json.replace_top_level_string(bytes, "model", Jason.decode!(original)["model"])

      assert restored == original
    end

    test "the lane's intent enforces an INLINE External ranking, with the efficient tier first" do
      {:ok, intent} = Registry.intent(Rig.routed_external_intent())

      assert {External, opts} = intent.strategy
      assert opts[:call] == :inline
      assert opts[:route_id] == Rig.routed_external_route_id()

      # The real HTTP client, not the in-process double. `Client.Stub` would
      # make this lane cheap and meaningless: the finding is what an encode,
      # a redaction pass over 400KB, a loopback round trip, a decode and a
      # target-key join cost, and the stub client skips four of the five.
      assert opts[:client] == Client.HTTP

      assert intent.mode == :enforce
      refute intent.pin
      assert length(intent.targets) == 2

      # The mirror image of the routed lane's declaration order, and
      # load-bearing for the same reason: the stub always selects the
      # FRONTIER target, so the efficient tier has to be declared first or an
      # enforced ranking would be byte-identical to declared order.
      assert [%{backend: "bench-standard"}, %{backend: "bench-frontier"}] = intent.targets
    end

    test "routed_external_decision!/0 reaches the stub and joins on the target key" do
      before = Rig.switchyard_hits()
      decision = Rig.routed_external_decision!()

      # The hop happened. Every failure mode of inline routing is a silent
      # fallback with a full table behind it, so this is the assertion that a
      # green `routed_external_ttft_added_p50_ms` is measuring a hop at all.
      assert decision.switchyard_hits == 1
      assert Rig.switchyard_hits() == before + 1

      # The strategy's own replay, not the router's fallback shape.
      assert decision.strategy == "external"
      assert decision.version == External.version()
      assert decision.call == "inline"
      assert decision.verdict == :inline_hit
      assert decision.fallback == nil

      # And the join matched by TARGET KEY, never by the decision's `model`
      # string (ADR-0082 decision 2).
      assert decision.selected_key == TargetKey.slug("bench-frontier", "claude-bench-frontier")
    end

    test "the enforced ranking moves the dispatched head off declared order" do
      decision = Rig.routed_external_decision!()

      assert decision.mode == :enforce
      assert decision.agrees
      assert decision.reason == :strategy
      assert decision.selected == "bench-frontier/claude-bench-frontier"

      # The discriminator, exactly as on the routed lane: `reason: :strategy`
      # is recorded on every enforced decision including one ranked back onto
      # declared order (ADR-0081 decision 4), so the DISPATCHED TARGET is
      # what separates a lane that joined a real decision from one that fell
      # back to declared order and measured the fallback path.
      refute decision.selected == "bench-standard/claude-bench-standard",
             "the routed_external lane dispatched the declared head — the External join is " <>
               "not being enforced, and the lane is measuring a fallback"
    end

    test "the --regression external_stall seed reaches the stub's latency and nothing else" do
      # The seed lives in a stub upstream rather than in the plug or in a
      # strategy, because what this gate measures is a HOP. So the intent it
      # produces has to be identical to a clean run's — a seed that also
      # changed the strategy would make the red run prove something about a
      # different gate.
      assert Rig.gateway_config("http://127.0.0.1:1", :external_stall) ==
               Rig.gateway_config("http://127.0.0.1:1", nil)

      assert Regression.switchyard_latency_ms(:external_stall) ==
               Switchyard.stall_latency_ms()

      assert Regression.switchyard_latency_ms(nil) == Switchyard.decision_latency_ms()

      # Large enough against a single-digit-millisecond ceiling that a red run
      # is unambiguous, and far under `Client.HTTP`'s 2,000ms inline timeout,
      # so the seeded lane measures a slow router rather than a client error.
      assert Switchyard.stall_latency_ms() > 10 * Switchyard.decision_latency_ms()
      assert Switchyard.stall_latency_ms() < 2_000
    end

    test "the routed_external arm opts out of shaping and owns its own session" do
      external = Rig.routed_external_headers("ixk_test")

      assert Rig.gateway_headers("ixk_test") -- external == []
      assert {"x-ixway-policy", Rig.routed_policy()} in external

      # One `Ixway.Shape.Sessions` entry per arm: no arm may inherit
      # another's shaping decision, and the rig arms shaping process-wide.
      for other <- [Rig.routed_headers("ixk_test"), Rig.unrouted_headers("ixk_test")] do
        assert List.keyfind(external, "x-ixway-session-id", 0) !=
                 List.keyfind(other, "x-ixway-session-id", 0)
      end
    end
  end

  describe "what the classified bench lane actually covers" do
    # The `classified_*` lane (ADR-0089 decision 5) is the only lane whose
    # strategy calls a MODEL, and it has an under-measurement mode none of
    # the others can have: blocking classifies a session **once**
    # (decision 4), so a lane whose requests shared a session id would pay a
    # judge on its first request and read `Classifier.Cache` on every one
    # after it — a full table of numbers for `:deferred`'s ETS lookup. On top
    # of that it shares every failure mode the External lane has: a withdrawn
    # consent, a body with no user text, an unloaded document and an ixway
    # role key are all well-formed declared-order fallbacks. So these tests
    # assert the three things a fallback or a cache hit could not produce:
    # the judge was called, the forecast came from `blocking_forecast`, and
    # the enforced ranking moved the dispatched head off declared order.
    setup context do
      Classifier.Cache.reset()
      regression = Map.get(context, :classifier_regression)
      rig = Rig.start!(regression, nil)

      on_exit(fn ->
        Rig.stop!(regression, rig.keepalive)
      end)

      {:ok, rig: rig}
    end

    test "classified_body!/0 is the heavy fixture turn addressed to the classified intent" do
      %{bytes: bytes, fixture: fixture} = Rig.classified_body!()
      original = File.read!(fixture)

      assert Jason.decode!(bytes)["model"] == Rig.classified_intent()
      assert byte_size(bytes) > 300_000

      {:ok, restored} =
        Json.replace_top_level_string(bytes, "model", Jason.decode!(original)["model"])

      assert restored == original
    end

    test "the body carries an ask for the judge to read, and a big one" do
      # `Ask.from_body/1` is most of what this lane's ceiling prices: it
      # redacts the opening user message before truncating it. A fixture
      # whose opening turn shrank to a sentence would leave the lane gating
      # a cache write and a tier partition, with the ceiling unchanged.
      %{bytes: bytes} = Rig.classified_body!()

      assert {:ok, ask} = Classifier.Ask.from_body(Jason.decode!(bytes))
      assert String.length(ask.opening) == Classifier.Ask.max_chars()
      assert ask.latest != ""
    end

    test "the lane's intent enforces a BLOCKING classification, capable tier first, pin off" do
      {:ok, intent} = Registry.intent(Rig.classified_intent())

      assert {Classifier, opts} = intent.strategy

      # `:blocking` is the mode decision 5 prices. `:deferred` is one ETS
      # read and belongs on no lane of its own; `:off` declines outright, and
      # either would leave this ceiling gating intent resolution.
      assert opts[:call] == :blocking
      assert opts[:client] == Classifier.Client.Loopback
      assert opts[:capable] == :frontier
      assert opts[:efficient] == :standard
      assert opts[:threshold] == 0.5

      # The two operator-owned documents, shipped under priv/ — their sha256
      # is the revision on every decision (ADR-0089 decision 2), so an
      # unreadable one is refused at intent load rather than fallen back on
      # per request.
      assert {:ok, _prompt} = Classifier.Document.fetch(opts[:prompt_file])
      assert {:ok, _card} = Classifier.Document.fetch(opts[:card_file])

      # Shadow would record a forecast and dispatch declared order; a pinned
      # session would keep the first tier whatever the judge said.
      assert intent.mode == :enforce
      refute intent.pin
      assert intent.requested_tier == :hint
      assert length(intent.targets) == 2

      # The routed lane's declaration order, not the External lane's, and
      # load-bearing for the routed lane's reason: the stub forecasts 0.9
      # against a 0.5 threshold, so the verdict is `:efficient` and the
      # capable tier has to be declared first or an enforced ranking would be
      # byte-identical to declared order.
      assert [%{backend: "bench-frontier"}, %{backend: "bench-standard"}] = intent.targets
      assert Rig.classified_p_solve() > opts[:threshold]
    end

    test "classified_decision!/0 calls the judge on the request path and ranks on its forecast" do
      before = Rig.judge_calls()
      decision = Rig.classified_decision!()

      # The judge ran. Every failure mode of a blocking classification is a
      # silent fallback with a full table behind it, so this is the assertion
      # that a green `classified_ttft_added_p50_ms` is measuring a judge call
      # at all.
      assert decision.judge_calls == 1
      assert Rig.judge_calls() == before + 1

      # And it ran *here*, inside `rank/3`, rather than being read back from
      # a verdict some earlier request cached — the distinction between this
      # lane and the `:deferred` mode it would silently become.
      assert decision.decision_source == :blocking_forecast
      assert decision.call == :blocking

      # The strategy's own replay, not `Ixway.Gateway.Router`'s fallback
      # shape, and the forecast the stub actually answered.
      assert decision.strategy == "classifier"
      assert decision.version == Classifier.version()
      assert decision.fallback == nil
      assert decision.p_solve == Rig.classified_p_solve()
      assert decision.threshold == 0.5

      # Both tiers survived the capability filter. A pool collapsed to one
      # side ranks nothing and still produces a full table.
      assert decision.capable_candidates == 1
      assert decision.efficient_candidates == 1

      # The revisions ADR-0089 decision 2 puts on every decision.
      assert "sha256:" <> _prompt = decision.prompt_revision
      assert "sha256:" <> _card = decision.card_revision
    end

    test "the shipped loopback traverses the gateway with an ETS-only routing key", %{rig: rig} do
      assert {:ok, key} = Keys.key_for_role("routing")
      assert key.id == rig.routing_key_id
      assert key.role == "routing"

      before = Rig.judge_calls()
      assert %{decision_source: :blocking_forecast, judge_calls: 1} = Rig.classified_decision!()
      assert Rig.judge_calls() == before + 1
    end

    test "the enforced ranking moves the dispatched head off declared order" do
      decision = Rig.classified_decision!()

      assert decision.verdict == :efficient
      assert decision.mode == :enforce
      assert decision.agrees
      assert decision.reason == :strategy
      assert decision.selected == "bench-standard/claude-bench-standard"

      # The discriminator, exactly as on the other two routed lanes:
      # `reason: :strategy` is recorded on every enforced decision including
      # one ranked back onto declared order (ADR-0081 decision 4), so the
      # DISPATCHED TARGET is what separates a lane that ranked on a forecast
      # from one that fell back and measured declared order.
      refute decision.selected == "bench-frontier/claude-bench-frontier",
             "the classified lane dispatched the declared head — the forecast is not being " <>
               "enforced, and the lane is measuring a fallback"
    end

    test "every classified request is its own session, which is what makes each one a FIRST one" do
      # ADR-0089 decision 4: blocking classifies a session once and every
      # later turn is a memory read. This is the assertion the whole lane
      # rests on — with one fixed session id, request two onwards would
      # measure `Classifier.Cache.lookup/2` and the ceiling would be gating
      # something it does not name.
      ids =
        for _request <- 1..50 do
          Rig.classified_headers("ixk_test")
          |> List.keyfind("x-ixway-session-id", 0)
          |> elem(1)
        end

      assert length(Enum.uniq(ids)) == 50

      headers = Rig.classified_headers("ixk_test")
      assert Rig.gateway_headers("ixk_test") -- headers == []

      # `shape: false`, like both routed arms: the rig arms shaping
      # process-wide and this fixture's metadata names a session, so without
      # the opt-out this ceiling would be gating a fold it does not name.
      assert {"x-ixway-policy", Rig.routed_policy()} in headers
      assert Rig.routed_policy_map().shape == false

      # And no arm anywhere else in the rig can collide with one of them.
      for other <- [
            Rig.routed_headers("ixk_test"),
            Rig.unrouted_headers("ixk_test"),
            Rig.routed_external_headers("ixk_test"),
            Rig.shaped_headers("ixk_test")
          ] do
        refute elem(List.keyfind(other, "x-ixway-session-id", 0), 1) in ids
      end
    end

    test "a judge call is worth making only once per session — the second turn reads the cache" do
      # The other half of decision 4, and the reason the lane must not share
      # a session: proved here rather than asserted in prose, so that the
      # per-request session id above is visibly buying something.
      %{bytes: bytes} = Rig.classified_body!()
      parsed = Jason.decode!(bytes)
      {:ok, intent} = Registry.intent(Rig.classified_intent())
      session = "classified-cache-test-session"

      route = fn ->
        {:ok, decision} =
          Router.route(Rig.classified_intent(),
            intent: intent,
            session_id: session,
            dialect: :anthropic,
            parsed_body: parsed
          )

        decision.strategy.replay
      end

      before = Rig.judge_calls()
      first = route.()
      after_first = Rig.judge_calls()
      second = route.()

      assert after_first == before + 1

      assert Rig.judge_calls() == after_first,
             "the second turn called the judge again; ADR-0089 decision 4 caches per session"

      assert first.decision_source == :blocking_forecast
      assert second.decision_source == :cached_forecast
      assert first.verdict == second.verdict
    end

    test "without operator consent the lane refuses to arm, loudly, naming the setting" do
      # ADR-0089 decision 5's boot half. The failure that matters is the
      # quiet one: an intent that loaded with the classifier declined would
      # dispatch declared order and fill `classified_*` with numbers for
      # intent resolution. It cannot — `validate_opts/1` refuses `:blocking`
      # while the setting is false, so an unconsented run dies at
      # `Rig.start!/2`'s registry reload with the setting named in the
      # message.
      config = Rig.gateway_config("http://127.0.0.1:1", nil)

      classified =
        Enum.find(config[:intents], &(&1.name == Rig.classified_intent()))

      # It loads with consent armed (the module setup armed it) …
      assert %Intent{} = Intent.from_config!(classified)

      # … and refuses without.
      System.put_env(@consent, "false")
      refute Classifier.on_path?()

      message = Regex.escape(Classifier.on_path_setting())

      assert_raise ArgumentError, ~r/#{message}/, fn ->
        Intent.from_config!(classified)
      end

      System.put_env(@consent, "true")
    end

    @tag classifier_regression: :classifier_stall
    test "the --regression classifier_stall seed reaches the judge's latency and nothing else" do
      # The seed lives in StubProvider's explicit judge-model response rather
      # than in the plug or a strategy, because this gate measures a JUDGE CALL. So the
      # configuration it produces has to be identical to a clean run's — a
      # seed that also changed the intent or its options would make the red
      # run prove something about a different gate.
      assert Rig.gateway_config("http://127.0.0.1:1", :classifier_stall) ==
               Rig.gateway_config("http://127.0.0.1:1", nil)

      assert Regression.classifier_sleep_ms(:classifier_stall) == Rig.judge_stall_ms()
      assert Regression.classifier_sleep_ms(nil) == Rig.judge_latency_ms()

      # Large enough against a single-digit-millisecond ceiling that a red
      # run is unambiguous, and far under the blocking receive timeout, so
      # the seeded lane measures a slow judge rather than a client timeout's
      # fallback path.
      assert Rig.judge_stall_ms() > 10 * Rig.judge_latency_ms()
      assert Rig.judge_stall_ms() < Classifier.timeout_ms(:blocking)

      # And the same constant the stub Switchyard charges for its own hop, so
      # `classifier_routing_p50` and `external_routing_p50` are two routing
      # decisions each charged an identical 2ms for the part that is not
      # ixway.
      assert Rig.judge_latency_ms() == Switchyard.decision_latency_ms()

      started = System.monotonic_time(:millisecond)
      assert %{decision_source: :blocking_forecast, judge_calls: 1} = Rig.classified_decision!()
      elapsed = System.monotonic_time(:millisecond) - started

      assert elapsed >= Rig.judge_stall_ms(),
             "the seeded request returned in #{elapsed}ms before the judge's declared stall"
    end
  end

  describe "parse_stub_profile!/1" do
    test "nil means no profile configured" do
      assert Rig.parse_stub_profile!(nil) == nil
    end

    @tag :regression
    test "resolves every preset name to its profile" do
      # Regression guard: an earlier version matched by calling
      # `String.to_existing_atom/1` on the CLI value first. That only
      # succeeds once something else has already forced
      # `Ixway.Bench.Profile` to load and intern its preset atoms, which
      # nothing guarantees on a fresh VM before this parses — a cold `mix
      # bench.capacity --stub-profile healthy` raised "unknown
      # --stub-profile" for a name the same error message listed as valid.
      # Matching by converting each *known* preset to a string instead
      # (`Ixway.Bench.Regression.parse/1`'s shape) forces the module to load
      # before any comparison happens, so the ordering hazard can't recur.
      for name <- Enum.map(Profile.preset_names(), &to_string/1) do
        assert %Profile{} = Rig.parse_stub_profile!(name)
      end
    end

    test "raises via Mix.raise for an unknown name" do
      assert_raise Mix.Error, ~r/unknown --stub-profile/, fn ->
        Rig.parse_stub_profile!("not-a-real-profile")
      end
    end
  end

  describe "parse_regression!/1" do
    test "nil means no regression armed" do
      assert Rig.parse_regression!(nil) == nil
    end

    test "resolves every seed name" do
      for name <- Enum.map(Regression.seeds(), &to_string/1) do
        assert Rig.parse_regression!(name) |> is_atom()
      end
    end

    test "raises via Mix.raise for an unknown seed" do
      assert_raise Mix.Error, ~r/unknown --regression/, fn ->
        Rig.parse_regression!("not-a-real-seed")
      end
    end
  end

  describe "what the shaped bench lane actually covers" do
    # The lane's own configuration, reproduced: the switch on, the lossy
    # `extractive_text` family the only one allowlisted, and the retrieval
    # channel on — without which no lossy family is offered at all
    # (`Ixway.Shape.decision/3`). `Ixway.Bench.Rig.start!/2` arms the same
    # three through the environment, because the environment is the only
    # layer that can arm a family the benchmark harness has not cleared.
    setup do
      original = Application.get_env(:ixway, Ixway.Shape, []) || []

      ShapingSettings.reset()
      Application.put_env(:ixway, Ixway.Shape, Keyword.put(original, :families, [Extractive]))
      ShapingSettings.enable()
      System.put_env("IXWAY_SHAPING_RETRIEVAL", "true")
      Shape.Breaker.reset()
      Cache.clear()
      Sessions.reset()
      Originals.reset()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Shape, original)
        ShapingSettings.reset()
        Shape.Breaker.reset()
        Cache.clear()
        Sessions.reset()
        Originals.reset()
      end)

      :ok
    end

    @owner "22222222-2222-2222-2222-222222222222"

    defp shape_bench_body do
      %{bytes: bytes} = Rig.shaped_body!()

      Shape.apply(bytes, :chat, :anthropic, Rig.shaped_session(), Rig.shaped_policy_map(),
        owner: @owner
      )
    end

    test "the lane folds five of the six blocks, and folds them identically on the memo hit" do
      # This lane gated the Splicer scan, the verdict memo and the family
      # dispatch and never a fold, because no lossless family is applicable
      # to a `:text` block. Arming the lossy `extractive_text` family is
      # what changed that, and this is the assertion the `shaped_*` ceilings
      # in bench/budget.json now stand on. If it goes red the ceilings are
      # measuring something other than what they say.
      %{bytes: bytes} = Rig.shaped_body!()

      ShapingSettings.with_fold_deadline(fn ->
        cold = shape_bench_body()

        assert cold.outcome == :shaped
        assert cold.candidates == 6
        assert length(cold.blocks) == 5
        assert Enum.all?(cold.blocks, &(&1.family == :extractive_text))
        assert byte_size(cold.body) < byte_size(bytes)

        markers = Enum.flat_map(cold.blocks, & &1.markers)
        assert length(markers) == 5
        assert Enum.all?(markers, &(&1 in Marker.scan(cold.body)))

        # The second turn is the one the lane actually measures: the client
        # resends its original tool results, the verdict memo answers without
        # running the family, and the bytes upstream must be the same ones —
        # different bytes on a later turn would be a prompt-cache miss ixway
        # caused, which is the whole reason a verdict is pure.
        warm = shape_bench_body()

        assert warm.outcome == :shaped
        assert warm.body == cold.body
        assert Enum.flat_map(warm.blocks, & &1.markers) == markers
      end)
    end

    test "Rig.shaped_fold!/1 reports what the run prints, and reports a real fold" do
      # The line `mix bench.overhead` prints above the shaped table comes
      # from here. A summary that drifted from the lane's actual arm would
      # be worse than no summary.
      ShapingSettings.with_fold_deadline(fn ->
        fold = Rig.shaped_fold!(@owner)

        assert fold.outcome == :shaped
        assert fold.families == ["extractive_text"]
        assert fold.folded_blocks == 5
        assert fold.candidates == 6
        assert fold.bytes_after < fold.bytes_before
      end)
    end

    test "no LOSSLESS family is applicable to any bench block — the fold is the lossy one" do
      # All six tool_result blocks in cc-2.1.332-content-bridge/015 classify :text,
      # and each shipped lossless family gates on a classification it is
      # not. That has not changed; what changed is that the lane now arms a
      # family which does claim :text. Keeping this scoped to the lossless
      # set is what stops "the lane folds" being read as "the lane exercises
      # json_array".
      %{bytes: bytes} = Rig.shaped_body!()
      {:ok, spans} = Splicer.scan(bytes)

      assert length(spans) == 6

      applicable =
        Enum.count(spans, fn span ->
          text = bytes |> Splicer.slice(span) |> Jason.decode!()

          assert is_binary(text)
          assert Classify.family(text) == :text

          for family <- Shape.available_families(), not Shape.lossy?(family) do
            refute family.applicable?(text, :string),
                   "#{inspect(family)} is applicable to a bench block; the lane's prose is stale"
          end

          Extractive.applicable?(text, :string)
        end)

      # Five past the family's 1,024-byte floor; the fourth block is 349
      # bytes and is left as the client sent it.
      assert applicable == 5
    end

    test "no tool_result anywhere in the committed corpus is foldable either" do
      # bench/budget.json and AGENTS.md both make the claim about the whole
      # corpus, not just the bench fixture, so the tripwire has to cover the
      # whole corpus or the prose is a promise nothing keeps.
      texts =
        "test/support/fixtures/sessions/*/*.request.json"
        |> Path.wildcard()
        |> Enum.flat_map(&tool_result_texts/1)

      assert length(texts) > 40, "the corpus shrank; this claim covers fewer files than it says"

      for text <- texts, is_binary(text) do
        assert Classify.family(text) == :text

        for family <- Shape.available_families(), not Shape.lossy?(family) do
          refute family.applicable?(text, :string),
                 "a committed fixture is now foldable by #{inspect(family)} — widen the shaped " <>
                   "bench lane and re-record its ceilings, and correct bench/budget.json"
        end
      end
    end

    defp tool_result_texts(path) do
      path
      |> File.read!()
      |> Jason.decode!()
      |> Map.get("messages", [])
      |> Enum.flat_map(fn
        %{"content" => blocks} when is_list(blocks) -> blocks
        _message -> []
      end)
      |> Enum.filter(&match?(%{"type" => "tool_result"}, &1))
      |> Enum.map(& &1["content"])
    end

    test "every bench block is inside the extractive ceiling — which is why the lane folds at all" do
      # A block over a family's `block_ceiling/1` is declined before it is
      # classified, and a declined block costs the scan and nothing more. If
      # the fixture's blocks ever grew past this the lane would silently go
      # back to measuring the scan, with the ceilings unchanged.
      %{bytes: bytes} = Rig.shaped_body!()
      {:ok, spans} = Splicer.scan(bytes)

      for span <- spans do
        assert span.len <= Shape.block_ceiling(Extractive)

        # And inside every other family's too, so nothing anywhere in the
        # lane is exercising the decline path by accident.
        for family <- Shape.available_families() do
          assert span.len <= Shape.block_ceiling(family)
        end
      end
    end
  end
end
