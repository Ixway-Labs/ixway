defmodule Ixway.Observe.RoutingAuditTest do
  @moduledoc """
  Calibration of ADR-0081's two routing invariants, from both sides.

  The stickiness check exists to separate a switch nothing accounts for from
  one the recorded decision explains, and a check that accepts *any* reason
  would pass on every corpus — `reason` is never null on a routed decision.
  So each accepted cause is pinned beside a rejected neighbour.

  The disagreement check reports rows rather than findings on purpose: a
  shadow strategy disagreeing is what shadow is for. What is asserted here is
  that the row is computed correctly and prints anyway, including the low
  sample marker an operator needs before reading a rate off three requests.

  Rows are seeded directly, the way `Ixway.Observe.ShapingAuditTest` seeds
  them: the audit reads stored `routing_decision` maps, and the ones it
  exists to find are ones the router should never write.

  One case is the exception, and has to be: the `pin: false` pair at the
  bottom drives the real `Ixway.Gateway.Router` and seeds what *it* recorded,
  because the defect there was the router and the audit disagreeing about
  what a de-escalation is. Seeding a hand-written reason would have asserted
  our own assumption twice. That case reloads the gateway registry, which is
  why this module is not async.
  """

  use Ixway.DataCase, async: false

  import Ixway.AuditCheck, only: [findings: 1]

  alias Ixway.Gateway.{Capability, IntentSessions, Keys, Registry, Router}
  alias Ixway.Gateway.Routing.Stage
  alias Ixway.Observe.Routing

  setup do
    {:ok, key, _token} = Keys.create_key(%{name: "routing-#{System.unique_integer([:positive])}"})
    %{key: key}
  end

  describe "intent resolution stickiness" do
    test "a switch with nothing recorded as its cause flags, and is named", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))
      switched = seed_request(ctx, session, at: 200, selected: target("b"))

      assert [finding] = findings("intent resolution stickiness")
      assert finding =~ session
      assert finding =~ "resolved through ixway/auto"
      assert finding =~ "switched target 1 time(s) with nothing recorded as the cause"
      assert finding =~ "dispatched a/m, b/m"
      assert finding =~ "first uncaused at request #{switched}"
    end

    test "a strategy-caused switch is accounted for", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))
      seed_request(ctx, session, at: 200, selected: target("b"), reason: "strategy")

      assert findings("intent resolution stickiness") == []
    end

    test "a pinned_target_unavailable switch is accounted for", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))

      seed_request(ctx, session,
        at: 200,
        selected: target("b"),
        reason: "pinned_target_unavailable"
      )

      assert findings("intent resolution stickiness") == []
    end

    test "a cooldown exclusion is accounted for", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))

      seed_request(ctx, session,
        at: 200,
        selected: target("b"),
        excluded: [%{"target" => target("a"), "reason" => "cooldown"}]
      )

      assert findings("intent resolution stickiness") == []
    end

    test "a diverted attempt is accounted for", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))

      seed_request(ctx, session,
        at: 200,
        selected: target("b"),
        attempts: [
          %{"target" => target("a"), "outcome" => %{"kind" => "diverted"}},
          %{"target" => target("b"), "outcome" => %{"kind" => "relayed"}}
        ]
      )

      assert findings("intent resolution stickiness") == []
    end

    test "declared_order explains nothing and is not accepted as a cause", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))
      seed_request(ctx, session, at: 200, selected: target("b"), reason: "declared_order")

      assert [_finding] = findings("intent resolution stickiness")
    end

    # ADR-0087, from a live read: a harness naming sonnet for a
    # small turn and opus for the main loop moves the target on every
    # alternation, and ADR-0083's floor is what moved it. The client asked.
    test "a switch the requested-model floor caused is accounted for", ctx do
      session = seed_session()

      seed_request(ctx, session,
        at: 300,
        selected: target("a"),
        reason: "declared_order",
        constraints: %{"capability" => "standard", "capability_source" => "intent"}
      )

      seed_request(ctx, session,
        at: 200,
        selected: target("b"),
        reason: "declared_order",
        constraints: %{"capability" => "frontier", "capability_source" => "requested_model"}
      )

      assert findings("intent resolution stickiness") == []
    end

    test "a switch between two requests at the same floor still flags", ctx do
      session = seed_session()
      floor = %{"capability" => "standard", "capability_source" => "intent"}

      seed_request(ctx, session,
        at: 300,
        selected: target("a"),
        reason: "declared_order",
        constraints: floor
      )

      seed_request(ctx, session,
        at: 200,
        selected: target("b"),
        reason: "declared_order",
        constraints: floor
      )

      assert [finding] = findings("intent resolution stickiness")
      assert finding =~ "switched target 1 time(s)"
    end

    # A decision from before ADR-0083 carries no floor at all. "Unknown" must
    # not read as "explained", or an older ledger's downgrade-era history
    # would excuse itself.
    test "an unrecorded floor on either side excuses nothing", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"), reason: "declared_order")

      seed_request(ctx, session,
        at: 200,
        selected: target("b"),
        reason: "declared_order",
        constraints: %{"capability" => "frontier", "capability_source" => "requested_model"}
      )

      assert [_finding] = findings("intent resolution stickiness")
    end

    test "a relayed attempt is not a failover and explains nothing", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))

      seed_request(ctx, session,
        at: 200,
        selected: target("b"),
        attempts: [%{"target" => target("b"), "outcome" => %{"kind" => "relayed"}}]
      )

      assert [_finding] = findings("intent resolution stickiness")
    end

    test "a switch away from a request whose every attempt failed needs no cause", ctx do
      # The live-traffic shape: the earlier request tried both
      # declared targets, both errored, and its recorded `selected` is
      # whichever candidate the attempt loop happened to try last — nothing
      # was actually delivered from it. The ordinary, successful request
      # after it "switches" with no reason of its own to give, because the
      # thing it switched away from never served a byte.
      session = seed_session()

      seed_request(ctx, session,
        at: 300,
        selected: target("b"),
        attempts: [
          %{"target" => target("a"), "outcome" => %{"kind" => "upstream_error"}},
          %{"target" => target("b"), "outcome" => %{"kind" => "upstream_error"}}
        ]
      )

      seed_request(ctx, session, at: 200, selected: target("a"))

      assert findings("intent resolution stickiness") == []
    end

    test "a fully failed request excuses only the very next switch, not a later one", ctx do
      session = seed_session()

      seed_request(ctx, session,
        at: 400,
        selected: target("b"),
        attempts: [
          %{"target" => target("a"), "outcome" => %{"kind" => "upstream_error"}},
          %{"target" => target("b"), "outcome" => %{"kind" => "upstream_error"}}
        ]
      )

      seed_request(ctx, session, at: 300, selected: target("a"))
      uncaused = seed_request(ctx, session, at: 200, selected: target("b"))

      assert [finding] = findings("intent resolution stickiness")
      assert finding =~ "switched target 1 time(s)"
      assert finding =~ uncaused
    end

    test "a session that never left its target is clean", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))
      seed_request(ctx, session, at: 200, selected: target("a"))
      seed_request(ctx, session, at: 100, selected: target("a"))

      assert findings("intent resolution stickiness") == []
    end

    test "two intents in one session are two resolutions, not a switch", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, intent: "ixway/auto", selected: target("a"))
      seed_request(ctx, session, at: 200, intent: "ixway/fast", selected: target("b"))

      assert findings("intent resolution stickiness") == []
    end

    test "only the uncaused switches are counted, and the first is named", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 400, selected: target("a"))
      seed_request(ctx, session, at: 300, selected: target("b"), reason: "strategy")
      uncaused = seed_request(ctx, session, at: 200, selected: target("c"))
      seed_request(ctx, session, at: 100, selected: target("d"), reason: "strategy")

      assert [finding] = findings("intent resolution stickiness")
      assert finding =~ "switched target 1 time(s)"
      assert finding =~ "a/m, b/m, c/m, and 1 more"
      assert finding =~ uncaused
    end

    test "the since bound scopes the check", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))
      seed_request(ctx, session, at: 200, selected: target("b"))

      assert Routing.stickiness_findings(nil) != []
      assert Routing.stickiness_findings(DateTime.add(DateTime.utc_now(), 3600, :second)) == []
    end
  end

  describe "strategy shadow disagreement" do
    test "the row carries the rate and the top three disagreeing heads", ctx do
      session = seed_session()

      for _ <- 1..6 do
        seed_request(ctx, session, at: 300, selected: target("a"), strategy: strategy(true))
      end

      for head <- ~w(b b b c c d e) do
        seed_request(ctx, session,
          at: 300,
          selected: target("a"),
          strategy: strategy(false, target(head))
        )
      end

      assert [{:note, text}] = Routing.disagreement_findings(nil)
      assert text =~ "ixway/auto via Ixway.Gateway.Routing.Stage (shadow)"
      assert text =~ "13 request(s), 7 disagreed with what was dispatched (53.8%)"
      assert text =~ "top shadow head(s): b/m (3), c/m (2), d/m (1)"
      refute text =~ "e/m"
      refute text =~ "low sample"
    end

    test "a disagreement row is never a finding, in either mode", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"), strategy: strategy(false))

      seed_request(ctx, session,
        at: 200,
        selected: target("a"),
        strategy: strategy(false, target("b"), "enforce")
      )

      assert findings("strategy shadow disagreement") == []
      assert length(Routing.disagreement_findings(nil)) == 2
    end

    test "an enforcing strategy's row still prints", ctx do
      session = seed_session()

      seed_request(ctx, session,
        at: 300,
        selected: target("a"),
        strategy: strategy(false, target("b"), "enforce")
      )

      assert [{:note, text}] = Routing.disagreement_findings(nil)
      assert text =~ "(enforce): 1 request(s), 1 disagreed"
    end

    test "a row under ten requests is marked low sample", ctx do
      session = seed_session()

      for _ <- 1..9 do
        seed_request(ctx, session, at: 300, selected: target("a"), strategy: strategy(true))
      end

      assert [{:note, text}] = Routing.disagreement_findings(nil)
      assert text =~ "9 request(s), 0 disagreed"
      assert text =~ "[low sample: under 10 requests]"
    end

    test "the tenth request clears the marker", ctx do
      session = seed_session()

      for _ <- 1..10 do
        seed_request(ctx, session, at: 300, selected: target("a"), strategy: strategy(true))
      end

      assert [{:note, text}] = Routing.disagreement_findings(nil)
      refute text =~ "low sample"
    end

    test "a decision with no strategy contributes no row", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"))

      assert Routing.disagreement_findings(nil) == []
    end

    test "the since bound scopes the check", ctx do
      session = seed_session()
      seed_request(ctx, session, at: 300, selected: target("a"), strategy: strategy(false))

      assert Routing.disagreement_findings(nil) != []
      assert Routing.disagreement_findings(DateTime.add(DateTime.utc_now(), 3600, :second)) == []
    end
  end

  describe "default intent downgrade" do
    setup :declare_two_tiers

    test "an opus-class request dispatched to a standard target flags", ctx do
      session = seed_session()

      first =
        seed_downgrade(ctx, session, at: 300, requested: "opus-model", selected: tier("sonnet"))

      seed_downgrade(ctx, session, at: 200, requested: "opus-model", selected: tier("sonnet"))

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "key #{ctx.key.id}"
      assert finding =~ "routed opus-model (frontier) through its default intent"
      assert finding =~ "to cloud/sonnet-model (standard)"
      assert finding =~ "on 2 request(s)"
      assert finding =~ "first request #{first}"
    end

    test "the same dispatch reached explicitly is not a downgrade", ctx do
      # A key default is what makes the requested model a floor. Without one
      # the client's model *is* the route, and nothing was overridden.
      session = seed_session()

      seed_downgrade(ctx, session,
        at: 300,
        requested: "opus-model",
        selected: tier("sonnet"),
        resolved_via: "explicit"
      )

      assert findings("default intent downgrade") == []
    end

    test "a requested model with no declared class contributes nothing", ctx do
      # Decision 4: that is an unknown, and `mix ixway.models.observed`
      # reports it. Reading it as a downgrade would flag every model that
      # shipped this morning.
      session = seed_session()

      seed_downgrade(ctx, session,
        at: 300,
        requested: "never-declared",
        selected: tier("sonnet")
      )

      assert findings("default intent downgrade") == []
    end

    test "an equal class is not a downgrade", ctx do
      session = seed_session()

      seed_downgrade(ctx, session,
        at: 300,
        requested: "sonnet-model",
        selected: tier("sonnet")
      )

      assert findings("default intent downgrade") == []
    end

    test "routing up is not a downgrade", ctx do
      session = seed_session()

      seed_downgrade(ctx, session, at: 300, requested: "sonnet-model", selected: tier("opus"))

      assert findings("default intent downgrade") == []
    end

    test "a dispatched target with no declared class flags nothing", ctx do
      # The comparison needs two classes. One missing is a declaration gap,
      # which the listing reports; it is not evidence of a downgrade.
      session = seed_session()

      seed_downgrade(ctx, session,
        at: 300,
        requested: "opus-model",
        selected: %{"backend" => "cloud", "model" => "undeclared-target"}
      )

      assert findings("default intent downgrade") == []
    end

    test "one requested model downgraded on one target only reports that target", ctx do
      session = seed_session()

      seed_downgrade(ctx, session, at: 400, requested: "opus-model", selected: tier("sonnet"))
      seed_downgrade(ctx, session, at: 300, requested: "opus-model", selected: tier("opus"))

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "cloud/sonnet-model"
      assert finding =~ "on 1 request(s)"
    end

    test "a principal default names the principal and the key it rode in on", ctx do
      # ADR-0086 decision 6: the floor is one code path, so the same downgrade
      # imposed one level up is the same finding — but an operator fixing it
      # edits the principal, not the key, so the finding has to say which.
      session = seed_session()
      principal = Ecto.UUID.generate()

      first =
        seed_downgrade(ctx, session,
          at: 300,
          requested: "opus-model",
          selected: tier("sonnet"),
          resolved_via: "principal_default_intent",
          constraints: policy(:principal, principal)
        )

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "principal #{principal} (key #{ctx.key.id})"
      assert finding =~ "routed opus-model (frontier) through its principal default intent"
      assert finding =~ "to cloud/sonnet-model (standard)"
      assert finding =~ "on 1 request(s)"
      assert finding =~ "first request #{first}"
    end

    test "a unit default names the unit path, the principal and the key", ctx do
      session = seed_session()
      principal = Ecto.UUID.generate()
      unit = Ecto.UUID.generate()

      seed_downgrade(ctx, session,
        at: 300,
        requested: "opus-model",
        selected: tier("sonnet"),
        resolved_via: "unit_default_intent",
        constraints: policy(:unit, principal, unit, "/eng/platform")
      )

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "unit /eng/platform (principal #{principal}, key #{ctx.key.id})"
      assert finding =~ "through its unit default intent"
    end

    test "the key level's wording is unchanged and carries no policy subject", ctx do
      # ADR-0083 shipped this sentence; a saved search for it keeps matching.
      session = seed_session()
      seed_downgrade(ctx, session, at: 300, requested: "opus-model", selected: tier("sonnet"))

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "key #{ctx.key.id} routed opus-model (frontier) through its default "
      refute finding =~ "principal"
      refute finding =~ "unit "
    end

    test "the three levels are three findings, not one", ctx do
      session = seed_session()
      principal = Ecto.UUID.generate()

      seed_downgrade(ctx, session, at: 400, requested: "opus-model", selected: tier("sonnet"))

      seed_downgrade(ctx, session,
        at: 300,
        requested: "opus-model",
        selected: tier("sonnet"),
        resolved_via: "principal_default_intent",
        constraints: policy(:principal, principal)
      )

      seed_downgrade(ctx, session,
        at: 200,
        requested: "opus-model",
        selected: tier("sonnet"),
        resolved_via: "unit_default_intent",
        constraints: policy(:unit, principal, Ecto.UUID.generate(), "/eng")
      )

      assert length(findings("default intent downgrade")) == 3
    end

    test "an undeclared requested model contributes nothing at any level", ctx do
      session = seed_session()

      for via <- ~w(key_default_intent principal_default_intent unit_default_intent) do
        seed_downgrade(ctx, session,
          at: 300,
          requested: "never-declared",
          selected: tier("sonnet"),
          resolved_via: via,
          constraints: policy(:principal, Ecto.UUID.generate())
        )
      end

      assert findings("default intent downgrade") == []
    end

    test "a fail_open decision records explicit and is not a downgrade", ctx do
      # Decision 5: `fail_open` keeps the `policy` map so the audit can say
      # which level declined — but the default did *not* apply, so the client
      # got its own model and nothing was routed below a floor.
      session = seed_session()
      principal = Ecto.UUID.generate()

      seed_downgrade(ctx, session,
        at: 300,
        requested: "opus-model",
        selected: tier("sonnet"),
        resolved_via: "explicit",
        constraints: Map.merge(policy(:principal, principal), %{"unknown_model" => "fail_open"})
      )

      assert findings("default intent downgrade") == []
    end

    test "the since bound scopes the check", ctx do
      session = seed_session()
      seed_downgrade(ctx, session, at: 300, requested: "opus-model", selected: tier("sonnet"))

      assert Routing.downgrade_findings(nil) != []
      assert Routing.downgrade_findings(DateTime.add(DateTime.utc_now(), 3600, :second)) == []
    end

    # ADR-0088 decision 4, with the fourth leg its correction
    # added. The exemption is a conjunction, so each case below removes
    # exactly one leg and the finding has to come back — an exemption that
    # swallowed a downgrade nobody chose would be the ADR-0083 defect
    # re-created with a waiver on top.
    test "the hint, enforce and strategy triple is exempt, and reported as a note", ctx do
      session = seed_session()
      seed_waived(ctx, session, at: 300)
      seed_waived(ctx, session, at: 200)

      assert findings("default intent downgrade") == []

      assert [{:note, note}] = Routing.downgrade_findings(nil)
      assert note =~ "ixway/hinted"
      assert note =~ "Ixway.Gateway.Routing.Stage in enforce"
      assert note =~ "routed below the requested tier on 2 request(s)"
      assert note =~ ~r/\d{4}-\d{2}-\d{2}T[\d:.]+Z to \d{4}-\d{2}-\d{2}T/
    end

    test "a hint whose strategy only ran in shadow is a finding", ctx do
      session = seed_session()
      seed_waived(ctx, session, at: 300, strategy: strategy(true, nil, "shadow"))

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "routed opus-model (frontier)"
      assert Enum.filter(Routing.downgrade_findings(nil), &match?({:note, _}, &1)) == []
    end

    test "a hint under enforce that the strategy never ranked is a finding", ctx do
      # `declared_order` is the strategy declining or falling back: the pool
      # reached it whole and it decided nothing, so the tier was lowered by
      # nobody — which is exactly what ADR-0083 forbids.
      session = seed_session()
      seed_waived(ctx, session, at: 300, reason: "declared_order")

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "routed opus-model (frontier)"
    end

    test "a hint whose strategy ranked but declared a fallback is a finding", ctx do
      # ADR-0088's correction, and the leg the live read was
      # missing: `reason: strategy` says the strategy ranked, not that it
      # decided. `Classifier` in `:deferred` ranks declared order on a cold
      # cache and says so on its replay. The router reinstates the floor on
      # these now, so this is the backstop for a row recorded before that.
      session = seed_session()
      seed_waived(ctx, session, at: 300, strategy: undecided_strategy())

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "routed opus-model (frontier)"
      assert Enum.filter(Routing.downgrade_findings(nil), &match?({:note, _}, &1)) == []
    end

    test "the note counts only the rows the strategy actually decided", ctx do
      session = seed_session()
      seed_waived(ctx, session, at: 400)
      seed_waived(ctx, session, at: 300, strategy: undecided_strategy())

      results = Routing.downgrade_findings(nil)

      assert [{:note, note}] = Enum.filter(results, &match?({:note, _}, &1))
      assert note =~ "on 1 request(s)"
      assert [_finding] = Enum.reject(results, &match?({:note, _}, &1))
    end

    test "an explicit null fallback is the strategy deciding, and stays exempt", ctx do
      # The shape the router writes on a decided decision: a replay whose
      # `fallback` is JSON null rather than absent. Postgres reads `->>` as
      # NULL either way, which is what the predicate's coalesce depends on.
      session = seed_session()
      seed_waived(ctx, session, at: 300, strategy: decided_strategy())

      assert findings("default intent downgrade") == []
      assert [{:note, note}] = Routing.downgrade_findings(nil)
      assert note =~ "on 1 request(s)"
    end

    test "an enforced strategy on an intent that never waived the floor is a finding", ctx do
      # The pre-ADR-0088 row shape: no `requested_tier` recorded at all. The
      # predicate coalesces for this — a NULL inside a negated conjunction
      # would have hidden every decision recorded before the field existed.
      session = seed_session()
      seed_waived(ctx, session, at: 300, constraints: nil)

      assert [finding] = findings("default intent downgrade")
      assert finding =~ "routed opus-model (frontier)"
    end

    test "the note counts only the waived requests that actually routed down", ctx do
      session = seed_session()
      seed_waived(ctx, session, at: 400)
      seed_waived(ctx, session, at: 300, selected: tier("opus"))

      assert [{:note, note}] = Routing.downgrade_findings(nil)
      assert note =~ "on 1 request(s)"
    end

    test "a waived downgrade beside an unwaived one is one finding and one note", ctx do
      session = seed_session()
      seed_waived(ctx, session, at: 400)
      seed_downgrade(ctx, session, at: 300, requested: "opus-model", selected: tier("sonnet"))

      results = Routing.downgrade_findings(nil)

      assert [finding] = Enum.reject(results, &match?({:note, _}, &1))
      assert finding =~ "key #{ctx.key.id} routed opus-model (frontier)"
      assert finding =~ "on 1 request(s)"

      assert [{:note, note}] = Enum.filter(results, &match?({:note, _}, &1))
      assert note =~ "on 1 request(s)"
    end

    test "each strategy on each intent is its own note", ctx do
      session = seed_session()
      seed_waived(ctx, session, at: 400)
      seed_waived(ctx, session, at: 300, intent: "ixway/other")

      notes = Enum.filter(Routing.downgrade_findings(nil), &match?({:note, _}, &1))

      assert length(notes) == 2
      assert Enum.any?(notes, fn {:note, note} -> note =~ "ixway/hinted" end)
      assert Enum.any?(notes, fn {:note, note} -> note =~ "ixway/other" end)
    end
  end

  describe "an enforcing strategy on a pin: false intent" do
    setup :configure_two_tier_intent

    test "the escalation and the de-escalation after it are both accounted for", ctx do
      # Turn one goes badly and the strategy escalates; turn two is settled
      # and it ranks the session back onto the efficient tier, which is also
      # the declared order. Both are the strategy deciding, so both carry
      # `reason: strategy` and the pair is one explained switch, not an
      # escalation followed by a target change nobody caused.
      escalated = route("audit-pair", error_loop())
      settled = route("audit-pair", edits_landing())

      assert escalated.selected.model == "claude-3-5-haiku-20241022"
      assert settled.selected.model == "llama-3-8b"

      session = seed_session()
      seed_decision(ctx, session, escalated, at: 300)
      seed_decision(ctx, session, settled, at: 200)

      assert findings("intent resolution stickiness") == []
    end
  end

  test "an empty corpus yields nothing from either check" do
    assert Routing.stickiness_findings(nil) == []
    assert Routing.disagreement_findings(nil) == []
  end

  ## The real-router fixture

  @backends [
    %{
      id: "local-a",
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:11434",
      engine: :ollama,
      models: ["llama-3-8b"],
      priority: 10
    },
    %{
      id: "cloud-anthropic",
      dialect: :anthropic,
      base_url: "https://api.anthropic.com",
      engine: :cloud,
      models: ["claude-3-5-haiku-20241022"],
      priority: 20
    }
  ]

  @capabilities [
    %{
      backend: "local-a",
      model: "llama-3-8b",
      class: :standard,
      capabilities: [:completion, :tools]
    },
    %{
      backend: "cloud-anthropic",
      model: "claude-3-5-haiku-20241022",
      class: :frontier,
      capabilities: [:completion, :tools]
    }
  ]

  defp configure_two_tier_intent(_context) do
    original = Application.fetch_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: @backends,
      declared_capabilities: @capabilities,
      intents: [
        %{
          name: "ixway/auto",
          capability: :standard,
          targets: [
            %{backend: "local-a", model: "llama-3-8b"},
            %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
          ],
          strategy: {Stage, [capable: :frontier, efficient: :standard]},
          mode: :enforce,
          pin: false
        }
      ]
    )

    :ok = Registry.reload()
    IntentSessions.reset()

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
      IntentSessions.reset()
    end)

    :ok
  end

  defp route(session_id, body) do
    assert {:ok, decision} =
             Router.route("ixway/auto", session_id: session_id, parsed_body: body)

    decision
  end

  # One turn's real decision, stored the way settlement stores it.
  defp seed_decision(ctx, session, decision, opts) do
    seed_request(ctx, session,
      at: Keyword.fetch!(opts, :at),
      intent: decision.intent,
      reason: to_string(decision.reason),
      selected: %{"backend" => decision.selected.backend, "model" => decision.selected.model}
    )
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

  defp target(backend), do: %{"backend" => backend, "model" => "m"}

  ## The downgrade fixture

  # Classes come from the live ETS descriptors at audit time, so the check
  # needs a declared pool rather than a seeded column. `Registry.reload/0`
  # on the way out puts the configured set back — `replace_declared/1` drops
  # every `:declared` row before it re-inserts.
  defp declare_two_tiers(_context) do
    Capability.put("cloud", "sonnet-model", [:completion], :declared, :standard)
    Capability.put("cloud", "opus-model", [:completion], :declared, :frontier)

    on_exit(fn -> Registry.reload() end)

    :ok
  end

  defp tier("sonnet"), do: %{"backend" => "cloud", "model" => "sonnet-model"}
  defp tier("opus"), do: %{"backend" => "cloud", "model" => "opus-model"}

  defp seed_downgrade(ctx, session, opts) do
    seed_request(ctx, session,
      at: Keyword.fetch!(opts, :at),
      resolved_via: Keyword.get(opts, :resolved_via, "key_default_intent"),
      requested_model: Keyword.fetch!(opts, :requested),
      selected: Keyword.fetch!(opts, :selected),
      constraints: Keyword.get(opts, :constraints),
      intent: Keyword.get(opts, :intent, "ixway/auto"),
      reason: Keyword.get(opts, :reason, "session_pin"),
      strategy: Keyword.get(opts, :strategy)
    )
  end

  # The ADR-0088 triple as the router writes it: the constraints say the tier
  # was a hint, the strategy ran in enforce, and it ranked this decision.
  # Each `opts` entry replaces one leg, which is how a test asks for the
  # exemption to *fail*.
  defp seed_waived(ctx, session, opts) do
    seed_downgrade(
      ctx,
      session,
      opts
      |> Keyword.put_new(:requested, "opus-model")
      |> Keyword.put_new(:selected, tier("sonnet"))
      |> Keyword.put_new(:intent, "ixway/hinted")
      |> Keyword.put_new(:reason, "strategy")
      |> Keyword.put_new(:constraints, %{"requested_tier" => "hint"})
      |> Keyword.put_new(:strategy, strategy(true, nil, "enforce"))
    )
  end

  # The `policy` map ADR-0086 decision 5 records beside a principal- or
  # unit-level decision: ids and a path, never a display name.
  defp policy(:principal, principal_id),
    do: %{
      "policy" => %{
        "level" => "principal",
        "principal_id" => principal_id,
        "unit_id" => nil,
        "unit_path" => nil
      }
    }

  defp policy(:unit, principal_id, unit_id, unit_path),
    do: %{
      "policy" => %{
        "level" => "unit",
        "principal_id" => principal_id,
        "unit_id" => unit_id,
        "unit_path" => unit_path
      }
    }

  defp strategy(agrees, head \\ nil, mode \\ "shadow") do
    %{
      "module" => "Ixway.Gateway.Routing.Stage",
      "mode" => mode,
      "replay" => %{},
      "ranked" => if(head, do: [head], else: []),
      "agrees" => agrees
    }
  end

  # ADR-0088's fourth leg. `strategy/3` records an empty replay, so its
  # `fallback` key is absent; these two spell the leg out — a strategy that
  # decided writes an explicit null, one that only ranked writes its reason.
  defp decided_strategy, do: with_replay(%{"fallback" => nil})

  defp undecided_strategy, do: with_replay(%{"fallback" => "no_cached_verdict"})

  defp with_replay(replay), do: %{strategy(true, nil, "enforce") | "replay" => replay}

  defp seed_session do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(id),
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        request_count: 1,
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  # One settled request carrying a routing decision. `at` is seconds ago, so
  # a caller orders a session's turns by counting down. Returns the id as a
  # UUID string.
  defp seed_request(%{key: key}, session, attrs) do
    unique = System.unique_integer([:positive])
    id = Ecto.UUID.generate()

    decision =
      %{
        "decision_id" => Ecto.UUID.generate(),
        # ADR-0083's two: how the route was reached, and what the client
        # actually named. Absent by default, which is what every decision the
        # stickiness cases seed looks like.
        "resolved_via" => Keyword.get(attrs, :resolved_via),
        "requested_model" => Keyword.get(attrs, :requested_model),
        # ADR-0086 decision 5: `constraints.policy` on a principal- or
        # unit-level decision, absent on a key-level one.
        "constraints" => Keyword.get(attrs, :constraints),
        "intent" => Keyword.get(attrs, :intent, "ixway/auto"),
        "reason" => Keyword.get(attrs, :reason, "session_pin"),
        "selected" => Keyword.fetch!(attrs, :selected),
        "excluded" => Keyword.get(attrs, :excluded, []),
        "attempts" => Keyword.get(attrs, :attempts, []),
        "strategy" => Keyword.get(attrs, :strategy)
      }

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "routing-#{unique}",
        session_source: "client_header",
        derived_session_id: Ecto.UUID.dump!(session),
        derived_at: DateTime.utc_now(),
        resolved_model: "m",
        status: "ok",
        requested_at: DateTime.add(DateTime.utc_now(), -Keyword.fetch!(attrs, :at), :second),
        usage: %{"input_tokens" => 100, "output_tokens" => 5},
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        routing_decision: decision,
        idempotency_key: :crypto.hash(:sha256, "routing-#{unique}"),
        chain_id: "routing-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "routing-row-#{unique}"),
        hash_version: 1,
        first_block_hash: :crypto.hash(:sha256, "block-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])

    id
  end
end
