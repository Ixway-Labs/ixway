defmodule Ixway.Gateway.RouterTest do
  # Drives routing through the application env and the Registry's shared
  # published topology, so these tests cannot run async.
  use ExUnit.Case, async: false

  alias Ixway.Gateway.{
    Capability,
    Intent,
    IntentSessions,
    Registry,
    RollingLatency,
    Router,
    RoutingScorer
  }

  alias Ixway.Gateway.Routing.{Declared, Live, Stage}
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.RoutingTestStrategy

  @backends [
    %{
      id: "local-a",
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:11434",
      engine: :ollama,
      models: ["llama-3-8b", "llama-3-70b", "llama-3-1b", "llama-3-70b:latest", "llama-unknown"],
      priority: 10
    },
    %{
      id: "local-b",
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:8000",
      engine: :vllm,
      models: ["llama-3-70b"],
      priority: 20
    },
    %{
      id: "cloud-anthropic",
      dialect: :anthropic,
      base_url: "https://api.anthropic.com",
      engine: :cloud,
      models: [
        "claude-haiku-4-5",
        "claude-3-5-haiku-20241022",
        "claude-fast",
        "claude-haiku",
        "claude-local",
        "llama-3-8b",
        "llama-3-70b"
      ],
      priority: 30
    },
    %{
      id: "google",
      provider: :google,
      engine: :cloud,
      models: ["gemini-3.5-flash"],
      priority: 40
    }
  ]

  @aliases [
    %{
      name: "claude-fast",
      targets: [
        %{backend: "local-a", model: "llama-3-8b"},
        %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
      ]
    },
    %{
      name: "claude-local",
      residency: :local_only,
      targets: [
        %{backend: "local-a", model: "llama-3-8b"},
        %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
      ]
    }
  ]

  @intents [
    %{
      name: "ixway/frontier",
      capability: :frontier,
      latency: :interactive,
      residency: :any,
      targets: [
        %{backend: "local-b", model: "llama-3-70b"},
        %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
      ]
    }
  ]

  @capabilities [
    %{
      backend: "local-b",
      model: "llama-3-70b",
      class: :frontier,
      capabilities: [:completion, :tools]
    },
    %{
      backend: "cloud-anthropic",
      model: "claude-3-5-haiku-20241022",
      class: :frontier,
      capabilities: [:completion, :tools, :vision]
    },
    # The two-tier pool the floor and the Stage strategy need: one standard
    # target, one frontier target, and one below the floor.
    %{
      backend: "local-a",
      model: "llama-3-8b",
      class: :standard,
      capabilities: [:completion, :tools]
    },
    %{
      backend: "local-a",
      model: "llama-3-1b",
      class: :light,
      capabilities: [:completion, :tools]
    }
  ]

  @tiered_targets [
    %{backend: "local-a", model: "llama-3-8b"},
    %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
  ]

  @tiered_models ["llama-3-8b", "claude-3-5-haiku-20241022"]

  setup do
    original = Application.fetch_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: @backends,
      aliases: @aliases,
      intents: @intents,
      declared_capabilities: @capabilities,
      intent_mappings: [
        %{id: "claude-haiku", pattern: "claude-haiku-*", intent: "ixway/frontier"}
      ]
    )

    # Also clears the cooldown table, so each test starts cold.
    :ok = Registry.reload()
    IntentSessions.reset()
    RoutingScorer.reset()

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
      IntentSessions.reset()
      RoutingScorer.reset()
    end)

    :ok
  end

  test "an explicit model resolves matching backends in priority order" do
    assert {:ok, decision} = Router.route("llama-3-70b")

    assert decision.resolved_via == :explicit

    assert Enum.map(decision.candidates, & &1.backend) ==
             ["local-a", "local-b", "cloud-anthropic"]

    assert decision.selected == %{backend: "local-a", model: "llama-3-70b"}
  end

  test "a provider-qualified ReqLLM model routes only to that provider and strips the qualifier" do
    assert {:ok, decision} = Router.route("google:gemini-3.5-flash")

    assert decision.requested_model == "google:gemini-3.5-flash"
    assert decision.candidates == [%{backend: "google", model: "gemini-3.5-flash"}]
    assert decision.selected == %{backend: "google", model: "gemini-3.5-flash"}
  end

  test "a colon in an ordinary model id is not mistaken for a provider qualifier" do
    assert {:ok, decision} = Router.route("llama-3-70b:latest")
    assert decision.selected == %{backend: "local-a", model: "llama-3-70b:latest"}
  end

  test "an alias resolves to its ordered targets" do
    assert {:ok, decision} = Router.route("claude-fast")

    assert decision.resolved_via == :alias

    assert decision.candidates == [
             %{backend: "local-a", model: "llama-3-8b"},
             %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
           ]

    assert decision.selected == %{backend: "local-a", model: "llama-3-8b"}
  end

  test "local-only aliases exclude cloud identity engines and explicitly remote Ollama" do
    {:ok, cloud} = Registry.backend("cloud-anthropic")
    Registry.put_backend(%{cloud | engine: :bedrock})
    assert {:ok, decision} = Router.route("claude-local")
    assert Enum.all?(decision.candidates, &(&1.backend == "local-a"))
    Registry.put_backend(%{cloud | engine: :vertex})
    assert {:ok, decision} = Router.route("claude-local")
    assert Enum.all?(decision.candidates, &(&1.backend == "local-a"))
    {:ok, local} = Registry.backend("local-a")
    Registry.put_backend(%{local | location: :cloud})
    assert {:error, :no_route} = Router.route("claude-local")
  end

  test "draining deployments and declared context ceilings filter before strategy selection" do
    {:ok, local} = Registry.backend("local-a")
    Registry.put_backend(%{local | lifecycle: :draining})
    assert {:ok, decision} = Router.route("claude-fast")
    assert decision.selected.backend == "cloud-anthropic"
    assert Enum.any?(decision.excluded, &(&1.reason == :deployment_unavailable))

    Registry.put_backend(%{local | model_profiles: %{"llama-3-8b" => %{"context_tokens" => 16}}})

    assert {:ok, decision} =
             Router.route("claude-fast",
               routing_features: %{input_tokens: 10, max_output_tokens: 8}
             )

    assert decision.selected.backend == "cloud-anthropic"
    assert Enum.any?(decision.excluded, &(&1.reason == :context_limit))
  end

  test "an intent resolves by declared order and records the frozen contract" do
    assert {:ok, decision} =
             Router.route("ixway/frontier",
               required_capabilities: [:tools],
               session_id: "session-a"
             )

    assert decision.resolved_via == :intent
    assert decision.intent == "ixway/frontier"
    assert decision.reason == :declared_order
    assert is_binary(decision.decision_id)
    assert decision.selected == %{backend: "local-b", model: "llama-3-70b"}
    assert decision.feature_values.required_capabilities == [:tools]
  end

  test "an accepted held-out artifact ranks and records replay data" do
    :ok =
      RoutingScorer.put(
        %{
          intent: "ixway/frontier",
          generation: "router-test-v1",
          threshold: 0.1,
          expires_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
          weights: %{"declared_rank" => -0.1},
          target_bias: %{
            "local-b:llama-3-70b" => 0.0,
            "cloud-anthropic:claude-3-5-haiku-20241022" => 2.0
          }
        },
        %{
          accepted: true,
          split: :session,
          test_samples: 100,
          ranked_score: 0.7,
          baseline_score: 0.5
        }
      )

    assert {:ok, decision} =
             Router.route("ixway/frontier", routing_features: %{input_tokens: 100})

    assert decision.selected.backend == "cloud-anthropic"
    assert decision.reason == :measured_routing
    assert decision.artifact_generation == "router-test-v1"
    assert decision.threshold == 0.1
    assert decision.fallback == %{backend: "local-b", model: "llama-3-70b"}
    assert length(decision.scores) == 2
  end

  test "an asserted session keeps its first intent resolution" do
    assert {:ok, first} = Router.route("ixway/frontier", session_id: "sticky")
    :ok = Registry.cooldown(first.selected.backend, 60_000)

    assert {:ok, second} = Router.route("ixway/frontier", session_id: "sticky")
    assert second.selected == %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
    assert second.reason == :pinned_target_unavailable

    # The cooldown is an explicit recorded cause; the pin itself is retained
    # rather than silently rewritten to the fallback.
    assert {:ok, pinned} = IntentSessions.lookup("sticky", "ixway/frontier")
    assert pinned == first.selected
  end

  test "mapped intent needs consent to the exact mapping id" do
    assert Registry.mapped_intent("claude-haiku-4-5", []) == :error

    assert {:ok, intent, mapping} =
             Registry.mapped_intent("claude-haiku-4-5", ["claude-haiku"])

    assert intent.name == "ixway/frontier"
    assert mapping.id == "claude-haiku"
  end

  test "intent capability filters are fail closed while explicit routing keeps unknown permissive" do
    Capability.put("local-b", "llama-3-70b", [:completion], :declared, :frontier)

    assert {:ok, intent_decision} =
             Router.route("ixway/frontier", required_capabilities: [:tools])

    assert intent_decision.selected.backend == "cloud-anthropic"

    assert Enum.any?(
             intent_decision.excluded,
             &match?(%{target: %{backend: "local-b"}, reason: {:missing_capability, :tools}}, &1)
           )

    assert {:ok, explicit_decision} = Router.route("llama-unknown")
    assert explicit_decision.selected.backend == "local-a"
  end

  test "residency :local_only excludes cloud backends and records why" do
    assert {:ok, decision} = Router.route("claude-local")

    assert Enum.map(decision.candidates, & &1.backend) == ["local-a"]

    assert [%{target: %{backend: "cloud-anthropic"}, reason: :residency_local_only}] =
             decision.excluded
  end

  test "a cooled-down backend is excluded with reason :cooldown" do
    :ok = Registry.cooldown("local-a", 60_000)

    assert {:ok, decision} = Router.route("claude-fast")

    assert decision.selected == %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
    refute Enum.any?(decision.candidates, &(&1.backend == "local-a"))

    assert Enum.any?(
             decision.excluded,
             &match?(%{target: %{backend: "local-a"}, reason: :cooldown}, &1)
           )
  end

  test "when every candidate is cooling down they are all kept, soonest to recover first" do
    # A cooldown is a preference for a healthy sibling, not admission control
    # (ADR-0172). With nothing to prefer, refusing turned one failure into
    # fifteen seconds of synthesized 503s on a single-backend route, so the
    # pool is dispatched anyway — ordered by remaining cooldown so the first
    # probe is the one most likely to have recovered — and the override is
    # recorded on the decision rather than hidden in an exclusion.
    :ok = Registry.cooldown("local-a", 60_000)
    :ok = Registry.cooldown("local-b", 20_000)
    :ok = Registry.cooldown("cloud-anthropic", 40_000)

    assert {:ok, decision} = Router.route("llama-3-70b")

    assert Enum.map(decision.candidates, & &1.backend) == [
             "local-b",
             "cloud-anthropic",
             "local-a"
           ]

    assert decision.selected.backend == "local-b"

    assert decision.feature_values.cooldown_overridden ==
             ["local-b", "cloud-anthropic", "local-a"]

    refute Enum.any?(decision.excluded, &(&1.reason == :cooldown))
  end

  test "an unknown model routes nowhere" do
    assert Router.route("model-that-matches-nothing") == {:error, :no_route}
  end

  # ADR-0269: the key's project model list bounds a direct request — an
  # explicit model or an alias — and leaves a profile on its own targets.
  test "a project model list narrows a direct request's candidates and spares a profile" do
    allowed = MapSet.new([{"local-b", "llama-3-70b"}, {"cloud-anthropic", "claude-fast"}])

    assert {:ok, decision} = Router.route("llama-3-70b", allowed_models: allowed)
    assert decision.candidates == [%{backend: "local-b", model: "llama-3-70b"}]

    assert Enum.map(decision.excluded, &{&1.target.backend, &1.reason}) == [
             {"local-a", :model_envelope},
             {"cloud-anthropic", :model_envelope}
           ]

    assert Router.route("claude-fast", allowed_models: allowed) == {:error, :model_forbidden}
    assert Router.route("llama-3-8b", allowed_models: allowed) == {:error, :model_forbidden}
    assert Router.route("llama-3-8b", allowed_models: MapSet.new()) == {:error, :model_forbidden}
    assert {:ok, _} = Router.route("llama-3-8b", allowed_models: nil)

    assert {:ok, profile} = Router.route("ixway/frontier", allowed_models: allowed)

    assert Enum.map(profile.candidates, & &1.backend) == ["local-b", "cloud-anthropic"]
  end

  test "the policy-override seam reorders candidates and records the policy id" do
    reverse = fn decision -> %{decision | candidates: Enum.reverse(decision.candidates)} end

    assert {:ok, decision} = Router.route("claude-fast", policy: {:test_policy, reverse})

    assert decision.policy_id == :test_policy

    assert Enum.map(decision.candidates, & &1.backend) == ["cloud-anthropic", "local-a"]
    assert decision.selected == %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
  end

  describe "routing strategies" do
    test "an intent runs the declared strategy by default and records it" do
      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "declared")

      assert decision.reason == :declared_order
      assert decision.strategy.module == "Ixway.Gateway.Routing.Declared"
      assert decision.strategy.mode == :shadow
      assert decision.strategy.replay.strategy == "declared"
      assert decision.strategy.ranked == decision.candidates
      assert decision.strategy.agrees
    end

    test "an alias decision carries no strategy record" do
      assert {:ok, decision} = Router.route("claude-fast")
      assert decision.strategy == nil
    end

    test "shadow mode records the ranking and dispatches declared order anyway" do
      configure_strategy({RoutingTestStrategy, []}, mode: :shadow)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "shadow")

      assert decision.selected.backend == "local-b"
      assert decision.reason == :declared_order
      assert Enum.map(decision.candidates, & &1.backend) == ["local-b", "cloud-anthropic"]

      assert Enum.map(decision.strategy.ranked, & &1.backend) ==
               ["cloud-anthropic", "local-b"]

      refute decision.strategy.agrees
      assert decision.strategy.replay.verdict == :reversed
    end

    test "enforce mode dispatches the ranking and names itself as the reason" do
      configure_strategy({RoutingTestStrategy, []}, mode: :enforce)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "enforce")

      assert decision.selected.backend == "cloud-anthropic"
      assert decision.reason == :strategy
      assert decision.strategy.agrees
    end

    # ADR-0271: an observe-only key's profile is honoured, but its strategy
    # only shadows.
    test "an observe-only request records an enforced strategy's ranking without dispatching it" do
      configure_strategy({RoutingTestStrategy, []}, mode: :enforce)

      assert {:ok, decision} =
               Router.route("ixway/frontier", session_id: "observed", observe_only: true)

      assert decision.selected.backend == "local-b"
      assert decision.reason == :declared_order
      assert decision.strategy.mode == :shadow
      assert hd(decision.strategy.ranked).backend == "cloud-anthropic"
      assert decision.constraints.observe_only
    end

    test "live ranking applies only with fresh and sufficient evidence for every candidate" do
      snapshot = RollingLatency.snapshot()
      on_exit(fn -> RollingLatency.publish(snapshot) end)
      configure_strategy({Live, []}, mode: :enforce, pin: false)

      now = System.system_time(:second)
      slow = {"local-b", "llama-3-70b", true}
      fast = {"cloud-anthropic", "claude-3-5-haiku-20241022", true}

      stats = %{
        samples: 5,
        last_sample_at: now,
        observed_at: now,
        ttft_ms: 100,
        duration_ms: 200,
        excluded: 0,
        window_seconds: 900
      }

      complete = %{slow => stats, fast => %{stats | ttft_ms: 10}}
      routing_opts = [routing_features: %{stream: true}]

      for insufficient <- [
            Map.delete(complete, slow),
            put_in(complete, [slow, :samples], 4),
            put_in(complete, [slow, :last_sample_at], now - 120),
            put_in(complete, [slow, :observed_at], now - 60),
            complete |> Map.delete(slow) |> Map.put(put_elem(slow, 2, false), stats)
          ] do
        :ok = RollingLatency.publish(insufficient)

        assert {:ok, decision} = Router.route("ixway/frontier", routing_opts)
        assert decision.selected.backend == "local-b"
        assert decision.reason == :declared_order
        assert decision.strategy.replay.fallback == :declined
      end

      :ok = RollingLatency.publish(complete)
      assert {:ok, decision} = Router.route("ixway/frontier", routing_opts)
      assert decision.selected.backend == "cloud-anthropic"
      assert decision.reason == :strategy

      configure_strategy({Live, []}, mode: :shadow, pin: false)
      assert {:ok, decision} = Router.route("ixway/frontier", routing_opts)
      assert decision.selected.backend == "local-b"
      assert decision.strategy.mode == :shadow
      assert hd(decision.strategy.ranked).backend == "cloud-anthropic"
    end

    test "a strategy that declines never claims to have decided the request" do
      # Declining is the one path that leaves `:declared_order` in force under
      # enforce: there is no ranking, so nothing the strategy did explains the
      # order. A strategy that *ranked* is a different case, below.
      configure_strategy({RoutingTestStrategy, [behaviour: :decline]}, mode: :enforce)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "declining")

      assert decision.reason == :declared_order
      assert decision.strategy.replay.fallback == :declined
    end

    test "a strategy that raises leaves declared order and records the exception" do
      configure_strategy({RoutingTestStrategy, [behaviour: :raise]}, mode: :enforce)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "raising")

      assert decision.selected.backend == "local-b"
      assert decision.reason == :declared_order
      assert decision.strategy.replay.fallback == {:raised, ArgumentError}
      assert decision.strategy.ranked == decision.candidates
    end

    test "a strategy that exits leaves declared order and records the exit" do
      # `rescue` does not catch an exit, and a `GenServer.call` timeout inside
      # a strategy is one — so before this clause existed the exit walked out
      # of the router and 500ed a proxied request.
      configure_strategy({RoutingTestStrategy, [behaviour: :exit]}, mode: :enforce)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "exiting")

      assert decision.selected.backend == "local-b"
      assert decision.reason == :declared_order
      assert decision.strategy.replay.fallback == {:exited, :boom}
      assert decision.strategy.ranked == decision.candidates

      assert %{"strategy" => %{"replay" => %{"fallback" => fallback}}} =
               decision |> RoutingDecision.to_map() |> Jason.encode!() |> Jason.decode!()

      assert fallback == %{"kind" => "exited", "reason" => ":boom"}
    end

    test "a strategy that throws leaves declared order and records the thrown value" do
      configure_strategy({RoutingTestStrategy, [behaviour: :throw]}, mode: :enforce)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "throwing")

      assert decision.selected.backend == "local-b"
      assert decision.reason == :declared_order
      assert decision.strategy.replay.fallback == {:threw, :boom}

      assert %{"strategy" => %{"replay" => %{"fallback" => fallback}}} =
               decision |> RoutingDecision.to_map() |> Jason.encode!() |> Jason.decode!()

      assert fallback == %{"kind" => "threw", "value" => ":boom"}
    end

    test "a ranking that drops a candidate is refused: scores order, they never filter" do
      configure_strategy({RoutingTestStrategy, [behaviour: :drop_one]}, mode: :enforce)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "dropping")

      assert Enum.map(decision.candidates, & &1.backend) == ["local-b", "cloud-anthropic"]
      assert decision.reason == :declared_order
      assert decision.strategy.replay.fallback == :not_a_permutation
    end

    test "a return that is not the contract at all falls back" do
      configure_strategy({RoutingTestStrategy, [behaviour: :garbage]}, mode: :enforce)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "garbage")

      assert decision.selected.backend == "local-b"
      assert decision.strategy.replay.fallback == :invalid_return
    end

    test "the strategy is handed the candidate snapshot, the prices, and the request shape" do
      configure_strategy({RoutingTestStrategy, [reply_to: self()]}, mode: :shadow)

      assert {:ok, decision} =
               Router.route("ixway/frontier",
                 session_id: "context",
                 required_capabilities: [:tools],
                 dialect: :anthropic,
                 parsed_body: %{"model" => "ixway/frontier"},
                 slo_ms: 2_000,
                 routing_features: %{
                   input_tokens: 100,
                   max_output_tokens: 64,
                   tool_count: 1,
                   message_count: 3,
                   input_bytes: 2_048
                 }
               )

      assert_received {:strategy_context, context}

      assert context.requested_model == "ixway/frontier"
      assert context.dialect == :anthropic
      assert context.session_id == "context"
      assert context.parsed_body == %{"model" => "ixway/frontier"}
      assert context.request.message_count == 3
      assert context.request.input_bytes == 2_048
      assert context.constraints.capability == :frontier
      assert context.intent.name == "ixway/frontier"

      # The whole reason the capture moved out of the plug: a strategy that
      # ranks on in-flight depth has to see it *before* it orders, and the
      # states recorded on the decision have to be the ones it saw.
      assert Enum.map(context.candidate_states, & &1["backend"]) ==
               Enum.map(decision.candidates, & &1.backend)

      assert Enum.all?(context.candidate_states, &Map.has_key?(&1, "inflight"))
      assert Enum.all?(context.candidate_states, &(&1["slo_ms"] == 2_000))
      assert context.candidate_states == decision.candidate_states

      # A thunk, not a map: pricing every candidate on every intent-routed
      # request bought nothing for a strategy that never reads a price, and
      # `RoutingTestStrategy` deliberately never forces it.
      assert is_function(context.prices, 0)
      assert MapSet.new(Map.keys(context.prices.())) == MapSet.new(decision.candidates)
    end

    test "a session pin outranks an enforcing strategy unless the intent turns it off" do
      # The pin is established under the default declared strategy.
      assert {:ok, first} = Router.route("ixway/frontier", session_id: "pinned")
      assert first.selected.backend == "local-b"

      configure_strategy({RoutingTestStrategy, []}, mode: :enforce, pin: true)

      assert {:ok, pinned} = Router.route("ixway/frontier", session_id: "pinned")
      assert pinned.selected.backend == "local-b"
      assert hd(pinned.strategy.ranked).backend == "cloud-anthropic"
      refute pinned.strategy.agrees

      configure_strategy({RoutingTestStrategy, []}, mode: :enforce, pin: false)

      assert {:ok, unpinned} = Router.route("ixway/frontier", session_id: "pinned")
      assert unpinned.selected.backend == "cloud-anthropic"
      assert unpinned.reason == :strategy
      assert unpinned.strategy.agrees
    end

    test "the recorded strategy survives the trace's JSON encoding" do
      configure_strategy({RoutingTestStrategy, [behaviour: :raise]}, mode: :shadow)

      assert {:ok, decision} = Router.route("ixway/frontier", session_id: "json")

      assert {:ok, encoded} = decision |> RoutingDecision.to_map() |> Jason.encode()

      assert %{"strategy" => %{"mode" => "shadow", "replay" => replay}} = Jason.decode!(encoded)
      assert replay["fallback"] == %{"kind" => "raised", "exception" => "ArgumentError"}
    end
  end

  describe "the capability class is a floor" do
    test "a standard intent admits a frontier target and refuses a lighter one" do
      configure_intent(
        capability: :standard,
        targets: @tiered_targets ++ [%{backend: "local-a", model: "llama-3-1b"}]
      )

      assert {:ok, decision} = Router.route("ixway/auto", session_id: "floor")

      # Standard and frontier both clear a standard floor, in declared order.
      assert Enum.map(decision.candidates, & &1.model) ==
               ["llama-3-8b", "claude-3-5-haiku-20241022"]

      # The light target is below the floor, and says which constraint.
      assert %{target: %{model: "llama-3-1b"}, reason: {:capability_class, :standard}} =
               Enum.find(decision.excluded, &(&1.target.model == "llama-3-1b"))
    end

    test "a frontier intent still refuses a standard target" do
      configure_intent(capability: :frontier, targets: @tiered_targets)

      assert {:ok, decision} = Router.route("ixway/auto", session_id: "ceiling")
      assert Enum.map(decision.candidates, & &1.model) == ["claude-3-5-haiku-20241022"]
    end

    test "an undescribed pair is still refused: silence is not a class" do
      configure_intent(
        capability: :light,
        targets: [%{backend: "local-a", model: "llama-3-70b"} | @tiered_targets]
      )

      assert {:ok, decision} = Router.route("ixway/auto", session_id: "unknown")
      refute Enum.any?(decision.candidates, &(&1.model == "llama-3-70b"))
    end

    test "the snapshot records each candidate's declared class for a strategy to rank on" do
      configure_intent(capability: :standard, targets: @tiered_targets)

      assert {:ok, decision} = Router.route("ixway/auto", session_id: "classes")

      assert Enum.map(decision.candidate_states, & &1["capability_class"]) ==
               ["standard", "frontier"]
    end
  end

  describe "the Stage strategy on a two-tier intent" do
    @stage_opts [capable: :frontier, efficient: :standard]

    test "shadow records the escalation while declared order is still dispatched" do
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {Stage, @stage_opts},
        mode: :shadow
      )

      assert {:ok, decision} =
               Router.route("ixway/auto",
                 session_id: "stage-shadow",
                 parsed_body: error_loop()
               )

      # Dispatched: declared order, unchanged.
      assert decision.selected.model == "llama-3-8b"
      assert decision.reason == :declared_order

      assert Enum.map(decision.candidates, & &1.model) ==
               ["llama-3-8b", "claude-3-5-haiku-20241022"]

      # Recorded: the frontier tier, and why.
      assert Enum.map(decision.strategy.ranked, & &1.model) ==
               ["claude-3-5-haiku-20241022", "llama-3-8b"]

      refute decision.strategy.agrees
      assert decision.strategy.replay.strategy == "stage"
      assert decision.strategy.replay.verdict == :capable
      assert decision.strategy.replay.decision_source == :signals
    end

    test "enforce dispatches the escalation and names the strategy as the reason" do
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {Stage, @stage_opts},
        mode: :enforce
      )

      assert {:ok, decision} =
               Router.route("ixway/auto",
                 session_id: "stage-enforce",
                 parsed_body: error_loop()
               )

      assert decision.selected.model == "claude-3-5-haiku-20241022"
      assert decision.reason == :strategy
      assert decision.strategy.agrees
    end

    test "a settled turn stays on the efficient tier and agrees with declared order" do
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {Stage, @stage_opts},
        mode: :enforce
      )

      assert {:ok, decision} =
               Router.route("ixway/auto",
                 session_id: "stage-settled",
                 parsed_body: edits_landing()
               )

      assert decision.selected.model == "llama-3-8b"
      assert decision.strategy.replay.verdict == :efficient
      assert decision.strategy.agrees

      # Agreeing with the declared order is still the strategy deciding
      # (ADR-0081 decision 4). Recording `:declared_order` here is what made a
      # de-escalation look uncaused to `mix ixway.audit`.
      assert decision.reason == :strategy
    end

    test "an unpinned session flips tiers between turns; a pinned one does not" do
      # Turn one goes badly and escalates.
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {Stage, @stage_opts},
        mode: :enforce,
        pin: false
      )

      assert {:ok, first} =
               Router.route("ixway/auto", session_id: "stage-flip", parsed_body: error_loop())

      assert first.selected.model == "claude-3-5-haiku-20241022"

      # Turn two is settled, and with no pin the strategy may hand it back.
      assert {:ok, second} =
               Router.route("ixway/auto", session_id: "stage-flip", parsed_body: edits_landing())

      assert second.selected.model == "llama-3-8b"

      assert Enum.map(second.strategy.ranked, & &1.model) ==
               ["llama-3-8b", "claude-3-5-haiku-20241022"]

      # Back on the efficient tier, which is also declared order — so the
      # strategy agrees with what was dispatched, and the decision still names
      # the strategy as the cause. The audit's stickiness invariant reads that
      # `reason`, and a de-escalation recorded as `:declared_order` is a
      # target switch with nothing accounting for it.
      assert second.strategy.agrees
      assert second.reason == :strategy

      # The same two turns, pinned: the first target is kept for the session's
      # life, which is a prompt-cache decision the operator makes explicitly.
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {Stage, @stage_opts},
        mode: :enforce,
        pin: true
      )

      assert {:ok, pinned_first} =
               Router.route("ixway/auto", session_id: "stage-pinned", parsed_body: error_loop())

      assert pinned_first.selected.model == "claude-3-5-haiku-20241022"

      assert {:ok, pinned_second} =
               Router.route("ixway/auto",
                 session_id: "stage-pinned",
                 parsed_body: edits_landing()
               )

      assert pinned_second.selected.model == "claude-3-5-haiku-20241022"
      assert pinned_second.reason == :session_pin
      assert hd(pinned_second.strategy.ranked).model == "llama-3-8b"
    end

    test "options that cannot configure a ranking are refused at intent load" do
      # Straight at the constructor rather than through `Registry.reload/0`:
      # the raise is the boot-time refusal, and routing it through the
      # registry process would only prove that a supervised GenServer dies.
      assert_raise ArgumentError, ~r/confidence_threshold/, fn ->
        Intent.from_config!(%{
          name: "ixway/auto",
          capability: :standard,
          targets: @tiered_targets,
          strategy: {Stage, [confidence_threshold: 1.5]}
        })
      end
    end
  end

  # ADR-0088's correction. Under `:hint` the requested model's class never
  # filters, so the whole `[standard, frontier]` pool reaches the
  # strategy and declared order is headed by the standard tier. The floor is
  # waived for a strategy that *decides*; a replay carrying a `fallback` is
  # the strategy saying it did not, and the tier would then be lowered by
  # nobody.
  describe "the requested-model floor is reinstated when the strategy did not decide" do
    test "a ranked result carrying a fallback gets the floor back and dispatches frontier" do
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {RoutingTestStrategy, [behaviour: :ranked_with_fallback]},
        mode: :enforce,
        requested_tier: :hint
      )

      assert {:ok, decision} = route_hint("reinstate-ranked", :frontier)

      # The strategy ranked declared order — the standard tier — and said on
      # its replay that it decided nothing.
      assert Enum.map(decision.strategy.ranked, & &1.model) ==
               ["llama-3-8b", "claude-3-5-haiku-20241022"]

      assert decision.strategy.replay.fallback == :no_cached_verdict

      # So the floor came back, and the frontier target is what dispatched.
      assert decision.selected.model == "claude-3-5-haiku-20241022"
      assert Enum.map(decision.candidates, & &1.model) == ["claude-3-5-haiku-20241022"]

      assert %{target: %{model: "llama-3-8b"}, reason: {:capability_class, :frontier}} =
               Enum.find(decision.excluded, &(&1.target.model == "llama-3-8b"))

      # Recorded as the ADR-0083 floor decision it is — and here the client's
      # own model is genuinely what raised the floor over the intent's
      # `:standard`, so it is named as the source.
      assert decision.constraints.floor_reinstated == :no_cached_verdict
      assert decision.constraints.capability == :frontier
      assert decision.constraints.capability_source == :requested_model

      # ...without rewriting what ADR-0081 decision 4 records about the
      # strategy. The candidates are what changed.
      assert decision.reason == :strategy
      assert decision.strategy.mode == :enforce
      refute decision.strategy.agrees
    end

    test "a genuine verdict reinstates nothing and its head still dispatches" do
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {Declared, []},
        mode: :enforce,
        requested_tier: :hint
      )

      assert {:ok, decision} = route_hint("reinstate-decided", :frontier)

      assert decision.strategy.replay.fallback == nil
      # The efficient tier answering a frontier request, because a strategy
      # an operator enforced chose it. That is the whole point of `:hint`.
      assert decision.selected.model == "llama-3-8b"
      assert Enum.map(decision.candidates, & &1.model) == @tiered_models
      assert decision.excluded == []
      refute Map.has_key?(decision.constraints, :floor_reinstated)
      assert decision.constraints.capability == :standard
      assert decision.constraints.capability_source == :intent
    end

    test "a bare :fallback reinstates too, and names why" do
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {RoutingTestStrategy, [behaviour: :decline]},
        mode: :enforce,
        requested_tier: :hint
      )

      assert {:ok, decision} = route_hint("reinstate-declined", :frontier)

      assert decision.selected.model == "claude-3-5-haiku-20241022"
      assert decision.constraints.floor_reinstated == :declined
      # Declining never reached `apply_ranking/3`, so the reason is untouched
      # here as well.
      assert decision.reason == :declared_order
    end

    test "a :floor intent is untouched: its floor ran before the strategy did" do
      configure_intent(
        capability: :standard,
        targets: @tiered_targets,
        strategy: {RoutingTestStrategy, [behaviour: :ranked_with_fallback]},
        mode: :enforce,
        requested_tier: :floor
      )

      assert {:ok, decision} = route_hint("reinstate-floor-intent", :frontier)

      assert decision.selected.model == "claude-3-5-haiku-20241022"
      assert Enum.map(decision.candidates, & &1.model) == ["claude-3-5-haiku-20241022"]
      refute Map.has_key?(decision.constraints, :requested_tier)
      refute Map.has_key?(decision.constraints, :floor_reinstated)
    end

    test "the reinstated floor is the higher of the requested class and the intent's own" do
      # ADR-0083 decision 1's arithmetic: a requested class raises a floor and
      # never lowers it. This intent declares `:frontier` and the client named
      # a `:standard`-class model, so the floor that comes back is the
      # intent's — recording the requested class flat would read a notch below
      # what actually filtered.
      configure_intent(
        capability: :frontier,
        targets: @tiered_targets,
        strategy: {RoutingTestStrategy, [behaviour: :ranked_with_fallback]},
        mode: :enforce,
        requested_tier: :hint
      )

      assert {:ok, decision} = route_hint("reinstate-higher", :standard)

      assert decision.constraints.floor_reinstated == :no_cached_verdict
      assert decision.constraints.capability == :frontier
      refute decision.constraints.capability == :standard
      assert decision.constraints.requested_class == :standard

      # And the source is the intent's, not the requested model's: the client
      # named a class *below* the floor in force, so it supplied no floor and
      # nothing may claim it did. `floor_reinstated` is what explains the
      # decision here; `capability_source` keeps its ADR-0083 meaning.
      assert decision.constraints.capability_source == :intent

      # The standard target never reached the strategy — the intent's own
      # `:frontier` class excluded it before the pool was assembled — so
      # reinstating excludes nothing it had not already excluded.
      assert decision.selected.model == "claude-3-5-haiku-20241022"
      assert Enum.map(decision.candidates, & &1.model) == ["claude-3-5-haiku-20241022"]

      assert [%{target: %{model: "llama-3-8b"}, reason: {:capability_class, :frontier}}] =
               decision.excluded
    end

    test "reinstating over a pool with no frontier tier is the ordinary empty outcome" do
      configure_intent(
        capability: :standard,
        targets: [%{backend: "local-a", model: "llama-3-8b"}],
        strategy: {RoutingTestStrategy, [behaviour: :ranked_with_fallback]},
        mode: :enforce,
        requested_tier: :hint
      )

      # Exactly what a `:floor` intent over the same pool answers: the
      # constraints left nothing routable, which is a 404 and not a downgrade.
      assert {:error, :intent_constraints} = route_hint("reinstate-empty", :frontier)
    end
  end

  # What the plug passes on a default-intent request: the intent's own
  # constraints with the class the client's model is declared at, built by
  # the one function that decides whether that class is a floor or a hint.
  defp route_hint(session_id, requested_class) do
    {:ok, intent} = Registry.intent("ixway/auto")
    {:ok, overrides} = Intent.parse_headers(%{})
    constraints = Intent.constraints(intent, overrides, [], requested_class)

    Router.route("ixway/auto", session_id: session_id, intent_constraints: constraints)
  end

  defp error_loop do
    messages =
      Enum.flat_map(1..5, fn _ ->
        [
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "t", "name" => "Bash", "input" => %{}}]
          },
          %{
            "role" => "user",
            "content" => [
              %{
                "type" => "tool_result",
                "tool_use_id" => "t",
                "content" => "Traceback (most recent call last):\n  ValueError"
              }
            ]
          }
        ]
      end)

    %{"model" => "ixway/auto", "messages" => messages}
  end

  defp edits_landing do
    %{
      "model" => "ixway/auto",
      "messages" => [
        %{
          "role" => "assistant",
          "content" => [%{"type" => "tool_use", "id" => "t", "name" => "Edit", "input" => %{}}]
        },
        %{
          "role" => "user",
          "content" => [
            %{"type" => "tool_result", "tool_use_id" => "t", "content" => "5 passed in 0.12s"}
          ]
        }
      ]
    }
  end

  # Added beside the declared intents rather than replacing them: the
  # `intent_mappings` entry in this module's config names `ixway/frontier`,
  # and the registry refuses a mapping whose intent is not declared.
  defp configure_intent(fields) do
    intent = Map.new([{:name, "ixway/auto"} | fields])
    config = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(config, :intents, @intents ++ [intent])
    )

    :ok = Registry.reload()
  end

  defp configure_strategy(strategy, opts) do
    intent =
      @intents
      |> hd()
      |> Map.put(:strategy, strategy)
      |> Map.put(:mode, Keyword.fetch!(opts, :mode))
      |> Map.put(:pin, Keyword.get(opts, :pin, true))

    config = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :intents, [intent]))
    :ok = Registry.reload()
  end
end
