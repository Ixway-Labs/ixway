defmodule Ixway.Observe.Routing.EvalTest do
  @moduledoc """
  ADR-0085's offline evaluation, over decisions the **real router** recorded.

  The decisions are not hand-written. `Ixway.Gateway.Router.route/2` ranks a
  real body through a real `Ixway.Gateway.Routing.Stage` in shadow, and what
  it recorded is stored the way settlement stores it — because the thing
  under test is whether a replay of that record reproduces that ranking, and
  seeding a replay map by hand would assert our own assumption twice.

  The fixture is arranged so every number in the report is checkable by hand.
  Five decisions across two sessions: an error loop escalates and a settled
  turn de-escalates, shadow dispatches declared order either way, so two
  decisions agree with what was dispatched and three do not. The two targets
  are priced an order of magnitude apart, which is what makes the cost delta
  a number rather than a rounding artefact.

  `async: false`: it reloads the gateway registry and refreshes the pricing
  ETS, both node-global.
  """

  use Ixway.DataCase, async: false

  import Ixway.ServedTurnFixtures

  alias Ixway.Gateway.{IntentSessions, Keys, Registry, Router, RoutingDecision}
  alias Ixway.Gateway.Routing.Stage
  alias Ixway.Observe.Routing.Eval
  alias Ixway.Observe.RoutingFeedback
  alias Ixway.Pricing.{PriceRow, Table}

  @efficient %{backend: "local-a", model: "llama-3-8b"}
  @capable %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}

  @intent "ixway/eval"

  # 1,000 input at $1/Mtok plus 100 output at $2/Mtok on the efficient tier;
  # ten times that on the capable one. Every figure the cost block reports is
  # a multiple of these two.
  @efficient_usd Decimal.new("0.0012")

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
    %{backend: "local-a", model: "llama-3-8b", class: :standard, capabilities: [:completion]},
    %{
      backend: "cloud-anthropic",
      model: "claude-3-5-haiku-20241022",
      class: :frontier,
      capabilities: [:completion]
    }
  ]

  setup do
    {:ok, key, _token} = Keys.create_key(%{name: "eval-#{System.unique_integer([:positive])}"})
    {:ok, other, _token} = Keys.create_key(%{name: "other-#{System.unique_integer([:positive])}"})
    %{key: key, other_key: other}
  end

  describe "the report over a shadow Stage window" do
    setup [:configure_intent, :seed_prices, :seed_window]

    test "counts the decisions it saw and replayed" do
      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.decisions == 5
      assert report.replayed == 5
      assert report.replay_callback

      assert report.skipped == %{
               intent_missing: 0,
               not_replayable: 0,
               no_offline_forecast: 0,
               fallback: %{}
             }
    end

    test "a strategy that is not the classifier gets no corpus and no judge's bill" do
      # ADR-0091's additions are the classifier's alone. `Stage` replays from
      # its own record, so a corpus of forecasts would describe nothing and a
      # judge's bill would be a bill nobody ran up.
      assert {:ok, report} = Eval.run(intent: @intent)

      refute Map.has_key?(report, :corpus)
      refute Map.has_key?(report.cost, :forecast_cost_usd)
      assert report.widened == 0
      refute report.waive_floor
    end

    @tag :tmp_dir
    test "a strategy nothing has loaded yet is still asked through replay/4", %{tmp_dir: dir} do
      # The module under evaluation is usually one no intent configures, so
      # nothing has loaded it. `function_exported?/3` alone answers false for
      # such a module and the evaluator silently fell through to `rank/3` —
      # which is what the first live read of `Capability` reported.
      strategy = unloaded_strategy(dir)
      refute :code.is_loaded(strategy)
      refute function_exported?(strategy, :replay, 4)

      assert {:ok, report} = Eval.run(intent: @intent, strategy: strategy)

      assert function_exported?(strategy, :replay, 4)
      assert report.replay_callback
      assert report.replayed == 5
    end

    test "agreement is measured against the dispatched target and the recorded head" do
      assert {:ok, report} = Eval.run(intent: @intent)

      # Shadow dispatched declared order — the efficient tier — on every turn.
      # The two settled turns rank there too; the three error loops do not.
      assert report.agreement_with_dispatched == %{count: 2, considered: 5, rate: 0.4}

      # Replaying the same strategy under the same opts must reproduce the
      # head it recorded on every decision. A number below 5 here means the
      # replay contract in ADR-0085 decision 1 is broken.
      assert report.agreement_with_recorded_head == %{count: 5, considered: 5, rate: 1.0}

      # Session A agrees on two of three decisions and session B on none of
      # two. Equal session weight is therefore (2/3 + 0/2) / 2, distinct from
      # the decision-weighted 2/5 above.
      assert report.session_weighted_agreement_with_dispatched == %{
               sessions: 2,
               count: 2,
               considered: 5,
               rate: 1 / 3
             }

      assert report.session_weighted_agreement_with_recorded_head == %{
               sessions: 2,
               count: 5,
               considered: 5,
               rate: 1.0
             }
    end

    test "one long session cannot dominate the session-weighted agreement", ctx do
      long_session = seed_session()
      short_session = seed_session()

      Enum.each(1..20, fn age ->
        seed_decision(ctx, long_session, edits_landing(), at: age)
      end)

      seed_decision(ctx, short_session, error_loop(), at: 30)

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.agreement_with_dispatched == %{
               count: 22,
               considered: 26,
               rate: 22 / 26
             }

      # The seeded five-decision window contributes two more sessions with
      # per-session rates 2/3 and 0. The new long and short sessions contribute
      # 1 and 0, so all four sessions receive exactly one quarter of the rate.
      assert report.session_weighted_agreement_with_dispatched == %{
               sessions: 4,
               count: 22,
               considered: 26,
               rate: (2 / 3 + 0 + 1 + 0) / 4
             }
    end

    test "session weighting falls back to derived identity and omits sessionless rows", ctx do
      derived_only = seed_session()
      route_only = seed_session()

      seed_decision(ctx, derived_only, edits_landing(), at: 20, asserted_session: nil)

      seed_decision(ctx, route_only, edits_landing(),
        at: 10,
        asserted_session: nil,
        derived_session: nil
      )

      assert {:ok, report} = Eval.run(intent: @intent)

      # Both new decisions remain in the ordinary decision-weighted measure.
      assert report.agreement_with_dispatched == %{count: 4, considered: 7, rate: 4 / 7}

      # Only the derived-only decision creates a third session. The row with
      # neither identity is omitted instead of being grouped into a synthetic
      # shared bucket.
      assert %{
               sessions: 3,
               count: 3,
               considered: 6,
               rate: rate
             } = report.session_weighted_agreement_with_dispatched

      assert_in_delta rate, 5 / 9, 1.0e-12
    end

    test "derived identity keeps a stitched conversation in one statistical session", ctx do
      stitched = seed_session()

      seed_decision(ctx, stitched, edits_landing(),
        at: 20,
        asserted_session: "header-before-break"
      )

      seed_decision(ctx, stitched, error_loop(),
        at: 10,
        asserted_session: "header-after-break"
      )

      assert {:ok, report} = Eval.run(intent: @intent)

      # The seeded window contributes two sessions; both new requests belong
      # to one durable derived session despite their asserted-id break.
      assert report.session_weighted_agreement_with_dispatched.sessions == 3
    end

    test "switches are counted per derived session, in request order" do
      # Session A ran efficient, capable, efficient — two switches. Session B
      # stayed capable for both of its turns.
      assert {:ok, report} = Eval.run(intent: @intent)
      assert report.switches_per_session == %{sessions: 2, switches: 2}
    end

    test "cost is the recorded usage at the replayed head's effective-dated rates" do
      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.cost.priced == 5
      assert report.cost.unpriced == 0

      # Five turns dispatched to the efficient tier at $0.0012 each.
      assert Decimal.equal?(report.cost.recorded_usd, Decimal.new("0.0060"))
      # Two would stay there; three would move to the tier that costs $0.012.
      assert Decimal.equal?(report.cost.replayed_usd, Decimal.new("0.0384"))
      assert Decimal.equal?(report.cost.delta_usd, Decimal.new("0.0324"))
    end

    test "a raised threshold moves the whole window onto the efficient tier" do
      assert {:ok, report} =
               Eval.run(intent: @intent, strategy_opts: [confidence_threshold: 0.99])

      assert report.replayed == 5
      # Nothing clears 0.99, so every turn falls open to the picker's default
      # — which is what was dispatched.
      assert report.agreement_with_dispatched.count == 5
      assert report.switches_per_session.switches == 0
      assert Decimal.equal?(report.cost.delta_usd, Decimal.new("0"))
    end

    test "the window bounds what is read" do
      assert {:ok, report} =
               Eval.run(intent: @intent, since: DateTime.add(DateTime.utc_now(), 60, :second))

      assert report.decisions == 0
      assert report.replayed == 0
      assert report.agreement_with_dispatched.rate == 0.0
    end

    test "the limit bounds what is read" do
      assert {:ok, report} = Eval.run(intent: @intent, limit: 2)
      assert report.decisions == 2
    end

    test "asserted session exclusions are repeatable, visible, and applied before the limit",
         ctx do
      missing = "session-that-is-not-in-the-window"

      assert {:ok, report} =
               Eval.run(
                 intent: @intent,
                 exclude_sessions: [missing, ctx.session_a, ctx.session_a],
                 limit: 2
               )

      assert report.exclusions == %{
               session_ids: Enum.sort([missing, ctx.session_a]),
               decisions: 3
             }

      # Session A held the first three rows in request order. Exclusion at
      # query time means it does not consume the limit; both session B rows
      # remain available for replay.
      assert report.decisions == 2
      assert report.replayed == 2
      assert report.session_weighted_agreement_with_dispatched.sessions == 1
    end

    test "every report carries its caveats, and they say it is not causal" do
      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.caveats == Eval.caveats()
      assert Enum.any?(report.caveats, &(&1 =~ "Not causal"))
      assert Enum.any?(report.caveats, &(&1 =~ "External is not replayable, inline or advisory"))
    end
  end

  describe "switch order" do
    setup [:configure_intent, :seed_prices]

    test "a session's requests are ordered by the clock, not by the struct", ctx do
      # Erlang compares DateTime structs field by field, and `microsecond`
      # sorts before `minute`: inside one hour, structural order is
      # microsecond order. Efficient, capable, efficient in time is two
      # switches; sorted structurally it read capable, efficient, efficient —
      # one — and the report's count depended on the fixture's clock.
      hour =
        %{DateTime.utc_now() | minute: 0, second: 0, microsecond: {0, 6}}
        |> DateTime.add(-1, :hour)

      session = seed_session()
      seed_decision(ctx, session, edits_landing(), requested_at: minute(hour, 1, 900_000))
      seed_decision(ctx, session, error_loop(), requested_at: minute(hour, 2, 100_000))
      seed_decision(ctx, session, edits_landing(), requested_at: minute(hour, 3, 500_000))

      assert {:ok, report} = Eval.run(intent: @intent)
      assert report.switches_per_session == %{sessions: 1, switches: 2}
    end
  end

  defp minute(hour, minute, microsecond),
    do: hour |> DateTime.add(minute, :minute) |> DateTime.add(microsecond, :microsecond)

  describe "outcome labels, conditioned on agreement" do
    setup [:configure_intent, :seed_prices, :seed_window]

    test "feedback under the key that made the request lands on its side of the split", ctx do
      record_feedback(ctx.key, ctx.disagreeing_decision, "failure")
      record_feedback(ctx.key, ctx.agreeing_decision, "success")

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.outcomes.feedback.agree == %{"success" => 1, "failure" => 0, "partial" => 0}

      assert report.outcomes.feedback.disagree == %{
               "success" => 0,
               "failure" => 1,
               "partial" => 0
             }

      assert report.outcomes.feedback.unmatched == 0
    end

    test "feedback from another key on the same decision is inert, and counted", ctx do
      # ADR-0085 decision 5: the match is `(decision_id, virtual_key_id)`.
      # A key's outcome about somebody else's decision must not move a number.
      record_feedback(ctx.other_key, ctx.disagreeing_decision, "success")

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.outcomes.feedback.unmatched == 1
      assert report.outcomes.feedback.agree == %{"success" => 0, "failure" => 0, "partial" => 0}

      assert report.outcomes.feedback.disagree == %{
               "success" => 0,
               "failure" => 0,
               "partial" => 0
             }
    end

    test "the session tier's outcome is reported in its own vocabulary", ctx do
      label_session(ctx.session_a, "delivered")

      assert {:ok, report} = Eval.run(intent: @intent)

      # Session A's three turns: two agreed, one did not. The label describes
      # the session, so it is counted once per decision on each side.
      assert report.outcomes.session.agree["delivered"] == 2
      assert report.outcomes.session.disagree["delivered"] == 1
      assert report.outcomes.session.agree["blocked"] == 0
    end

    test "an unlabeled session contributes nothing to either side" do
      assert {:ok, report} = Eval.run(intent: @intent)

      assert Enum.all?(report.outcomes.session.agree, fn {_label, n} -> n == 0 end)
      assert Enum.all?(report.outcomes.session.disagree, fn {_label, n} -> n == 0 end)
    end
  end

  describe "turn work products, joined through the turn each request served" do
    # ADR-0139. Session A is captured: turn 1 is carried by the agreeing and
    # the disagreeing decision, turn 2 by the settled one (which also still
    # carries turn 1 — the highest-seq boundary is the turn it served).
    # Session B captured nothing: its last request closed a turn, so under
    # ADR-0074 the first loop served that turn and the last serves the
    # still-open one.
    setup [:configure_intent, :seed_prices, :seed_window, :seed_turns]

    test "every decision in a turn carries the turn's hard products, by kind" do
      assert {:ok, report} = Eval.run(intent: @intent)
      products = report.outcomes.work_products

      assert Map.take(products.agree, ~w(commit test_run deployment no_product)) == %{
               "commit" => 1,
               "test_run" => 1,
               "deployment" => 0,
               "no_product" => 1
             }

      assert Map.take(products.disagree, ~w(commit test_run deployment no_product)) == %{
               "commit" => 1,
               "test_run" => 1,
               "deployment" => 1,
               "no_product" => 0
             }

      # Kinds overlap within a decision, so the decisions behind each side
      # are stated beside them: the agreeing and settled decisions, and the
      # disagreeing decision and session B's first loop.
      assert products.decisions == %{agree: 2, disagree: 2}
    end

    test "a turn whose decisions fall on both sides is counted as mixed" do
      assert {:ok, report} = Eval.run(intent: @intent)

      # Turn 1 holds an agreeing and a disagreeing decision; turn 2 only
      # agrees; the ephemeral turn only disagrees.
      assert report.outcomes.work_products.turns == %{agree: 2, disagree: 2, mixed: 1}
    end

    test "a product only the model saw is not hard evidence and is not counted" do
      assert {:ok, report} = Eval.run(intent: @intent)

      # Turn 1 also carries an `llm` answer. It is neither in the vocabulary
      # nor bumped into it, and turn 2 — labeled, with no detector-backed
      # product — reads `no_product` rather than being dropped.
      refute Map.has_key?(report.outcomes.work_products.agree, "answer")
      refute Map.has_key?(report.outcomes.work_products.disagree, "answer")
    end

    test "coverage says which decisions carry the label and why the rest do not" do
      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.label_coverage.replayed == 5

      assert report.label_coverage.work_products == %{
               labeled: 4,
               by_tier: %{stored: 3, ephemeral: 1},
               turn_unlabeled: 0,
               unplaced: 1
             }
    end

    test "the caveats state the attribution rule" do
      assert {:ok, report} = Eval.run(intent: @intent)

      assert Enum.any?(report.caveats, &(&1 =~ "every decision in a turn carries"))
    end
  end

  describe "turn work products without a label to read" do
    setup [:configure_intent, :seed_prices, :seed_window]

    test "a turn no label anchors is placed, counted, and contributes nothing", ctx do
      turn!(ctx.session_a, 1, [request_id(ctx.agreeing_decision)])

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.label_coverage.work_products == %{
               labeled: 0,
               by_tier: %{stored: 0, ephemeral: 0},
               turn_unlabeled: 1,
               unplaced: 4
             }

      assert Enum.all?(report.outcomes.work_products.agree, fn {_kind, n} -> n == 0 end)
      assert report.outcomes.work_products.decisions == %{agree: 0, disagree: 0}
      assert report.outcomes.work_products.turns == %{agree: 0, disagree: 0, mixed: 0}
    end

    test "feedback and session coverage count decisions, not rows", ctx do
      record_feedback(ctx.key, ctx.agreeing_decision, "success")
      record_feedback(ctx.key, ctx.agreeing_decision, "partial")
      record_feedback(ctx.other_key, ctx.disagreeing_decision, "failure")
      label_session(ctx.session_a, "delivered")

      assert {:ok, report} = Eval.run(intent: @intent)

      # Two rows on one decision are one labeled decision; another key's row
      # is inert and labels nothing. Session A's three decisions carry its
      # outcome; session B has none.
      assert report.label_coverage.feedback == 1
      assert report.label_coverage.session == 3
    end
  end

  describe "cost honesty" do
    setup [:configure_intent, :seed_prices]

    test "a row with no recorded cost is excluded and counted, never charged as zero", ctx do
      session = seed_session()
      seed_decision(ctx, session, error_loop(), at: 300, cost_usd: nil)

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.replayed == 1
      assert report.cost.priced == 0
      assert report.cost.unpriced == 1
      assert Decimal.equal?(report.cost.delta_usd, Decimal.new("0"))
    end

    test "a replayed head with no price in effect is excluded and counted", ctx do
      # The capable tier has no rows before the window opens, so the turn the
      # signals would escalate cannot be priced at all.
      Repo.delete_all(from p in PriceRow, where: p.pattern == ^@capable.model)
      :ok = Table.refresh()

      session = seed_session()
      seed_decision(ctx, session, error_loop(), at: 300)

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.replayed == 1
      assert report.cost.unpriced == 1
    end
  end

  describe "what it refuses to score" do
    test "a decision whose intent is no longer configured is skipped and counted", ctx do
      # No `configure_intent`: the registry has never heard of this name.
      session = seed_session()
      seed_raw_decision(ctx, session, at: 300)

      assert {:ok, report} = Eval.run(intent: @intent, strategy: Stage)

      assert report.decisions == 1
      assert report.replayed == 0
      assert report.skipped.intent_missing == 1
    end

    test "no configured intent and no --strategy is an error, not an empty report" do
      assert Eval.run(intent: @intent) == {:error, {:unknown_intent, @intent}}
    end

    test "a strategy that declines to replay is counted as not_replayable", ctx do
      configure_intent(%{strategy: {Ixway.RoutingTestStrategy, [behaviour: :replay_decline]}})
      seed_prices(ctx)

      session = seed_session()
      seed_decision(ctx, session, error_loop(), at: 300)

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.decisions == 1
      assert report.replayed == 0
      assert report.skipped.not_replayable == 1
      assert report.skipped.fallback == %{}
    end

    test "a strategy that raises leaves the decision unevaluated, not the report", ctx do
      configure_intent(%{strategy: {Ixway.RoutingTestStrategy, [behaviour: :reverse]}})
      seed_prices(ctx)

      session = seed_session()
      seed_decision(ctx, session, error_loop(), at: 300)

      assert {:ok, report} =
               Eval.run(
                 intent: @intent,
                 strategy_opts: [behaviour: :raise]
               )

      assert report.replayed == 0
      assert report.skipped.fallback == %{{:raised, ArgumentError} => 1}
    end

    test "a strategy that returns a non-permutation is refused the same way", ctx do
      configure_intent(%{strategy: {Ixway.RoutingTestStrategy, [behaviour: :reverse]}})
      seed_prices(ctx)

      session = seed_session()
      seed_decision(ctx, session, error_loop(), at: 300)

      assert {:ok, report} =
               Eval.run(intent: @intent, strategy_opts: [behaviour: :drop_one])

      assert report.skipped.fallback == %{not_a_permutation: 1}
    end
  end

  describe "incomplete recorded rankings" do
    setup [:configure_intent, :seed_prices]

    test "an absent recorded head is excluded from that agreement denominator", ctx do
      session = seed_session()
      seed_decision_without_recorded_head(ctx, session, error_loop(), at: 300)

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.replayed == 1
      assert report.agreement_with_dispatched.considered == 1
      assert report.agreement_with_recorded_head == %{count: 0, considered: 0, rate: 0.0}
    end
  end

  test "an empty corpus reports zeroes rather than failing" do
    configure_intent(%{})

    assert {:ok, report} = Eval.run(intent: @intent)
    assert report.decisions == 0
    assert report.exclusions == %{session_ids: [], decisions: 0}
    assert report.session_weighted_agreement_with_dispatched.rate == nil
    assert report.session_weighted_agreement_with_dispatched.sessions == 0
    assert report.cost.priced == 0
    assert Decimal.equal?(report.cost.delta_usd, Decimal.new("0"))

    assert report.label_coverage == %{
             replayed: 0,
             feedback: 0,
             session: 0,
             work_products: %{
               labeled: 0,
               by_tier: %{stored: 0, ephemeral: 0},
               turn_unlabeled: 0,
               unplaced: 0
             }
           }
  end

  ## Fixture

  # Unloading the shared RoutingTestStrategy discards its coverage for the
  # whole VM. Give the evaluator a private BEAM it must load from disk.
  defp unloaded_strategy(dir) do
    {:module, strategy, beam, _} =
      defmodule ColdStrategy do
        @behaviour Ixway.Gateway.Routing.Strategy

        @impl true
        def rank(_, _, _), do: :fallback

        @impl true
        defdelegate replay(recorded, context, candidates, opts), to: Ixway.RoutingTestStrategy
      end

    path = Path.join(dir, "#{strategy}.beam")

    on_exit(fn ->
      Code.delete_path(dir)
      :code.delete(strategy)
      :code.purge(strategy)
      File.rm(path)
    end)

    File.write!(path, beam)
    :code.delete(strategy)
    :code.purge(strategy)
    true = Code.append_path(dir)
    strategy
  end

  defp configure_intent(context) do
    original = Application.fetch_env(:ixway, Ixway.Gateway)
    strategy = Map.get(context, :strategy, {Stage, [capable: :frontier, efficient: :standard]})

    Application.put_env(:ixway, Ixway.Gateway,
      backends: @backends,
      declared_capabilities: @capabilities,
      intents: [
        %{
          name: @intent,
          capability: :standard,
          targets: [@efficient, @capable],
          strategy: strategy,
          mode: :shadow,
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

  defp seed_prices(_context) do
    rows =
      for {model, input, output} <- [
            {@efficient.model, "1.00", "2.00"},
            {@capable.model, "10.00", "20.00"}
          ],
          {usage_type, rate} <- [{"input", input}, {"output", output}] do
        %{
          id: Ecto.UUID.generate(),
          pattern: model,
          usage_type: usage_type,
          usd_per_million: Decimal.new(rate),
          effective_from: ~U[2020-01-01 00:00:00Z],
          provenance: "catalog",
          inserted_at: DateTime.utc_now(:second),
          updated_at: DateTime.utc_now(:second)
        }
      end

    Repo.insert_all(PriceRow, rows)
    :ok = Table.refresh()
    on_exit(&Table.refresh/0)

    :ok
  end

  # Two sessions, five turns. A: settled, error loop, settled. B: two error
  # loops. Every turn is dispatched to the efficient tier because the
  # strategy is in shadow, so `cost_usd` is the efficient tier's price
  # throughout.
  defp seed_window(context) do
    session_a = seed_session()
    session_b = seed_session()

    agreeing = seed_decision(context, session_a, edits_landing(), at: 500)
    disagreeing = seed_decision(context, session_a, error_loop(), at: 400)
    settled = seed_decision(context, session_a, edits_landing(), at: 300)
    first_loop = seed_decision(context, session_b, error_loop(), at: 200)
    last_loop = seed_decision(context, session_b, error_loop(), at: 100)

    %{
      session_a: session_a,
      session_b: session_b,
      agreeing_decision: agreeing,
      disagreeing_decision: disagreeing,
      settled_decision: settled,
      first_loop_decision: first_loop,
      last_loop_decision: last_loop
    }
  end

  # ADR-0139's two placements over `seed_window/1`'s requests. Session A was
  # captured: turn 1 is carried by the agreeing and disagreeing decisions and
  # records a detector-found commit, a confirmed test run and an answer only
  # the model saw; turn 2 is carried by the settled decision — beside turn 1,
  # which it still holds in its prompt — and is labeled with nothing hard.
  # Session B captured nothing: its last loop closed a turn that recorded a
  # deployment, so its first loop is the run that served it.
  defp seed_turns(context) do
    agreeing = request_id(context.agreeing_decision)
    disagreeing = request_id(context.disagreeing_decision)
    settled = request_id(context.settled_decision)

    turn_one = turn!(context.session_a, 1, [agreeing, disagreeing, settled])
    insight_one = label_turn!(turn_one)
    product!(insight_one, turn_one, "commit", "deterministic")
    product!(insight_one, turn_one, "test_run", "confirmed")
    product!(insight_one, turn_one, "answer", "llm")

    turn_two = turn!(context.session_a, 3, [settled])
    label_turn!(turn_two)

    closed = insight!("session-b")
    anchor!(request_id(context.last_loop_decision), closed)
    product!(closed, nil, "deployment", "deterministic")

    :ok
  end

  defp request_id(decision_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: fragment("?->>'decision_id'", r.routing_decision) == ^decision_id,
        select: type(r.id, Ecto.UUID)
    )
  end

  # One turn, ranked by the real router and stored the way settlement stores
  # it. Returns the decision id the feedback endpoint would have disclosed.
  defp seed_decision(context, session, body, opts) do
    assert {:ok, decision} =
             Router.route(@intent, session_id: session, parsed_body: body)

    insert_request(
      context,
      session,
      RoutingDecision.to_map(decision),
      Keyword.put_new(opts, :cost_usd, @efficient_usd)
    )

    decision.decision_id
  end

  defp seed_decision_without_recorded_head(context, session, body, opts) do
    assert {:ok, decision} =
             Router.route(@intent, session_id: session, parsed_body: body)

    stored = RoutingDecision.to_map(decision)
    stored = update_in(stored, [:strategy], &Map.delete(&1, :ranked))

    insert_request(context, session, stored,
      at: Keyword.fetch!(opts, :at),
      cost_usd: Keyword.get(opts, :cost_usd, @efficient_usd)
    )
  end

  # A decision with no router behind it — for the case where the intent it
  # names is not configured, so `Router.route/2` could not have produced one.
  defp seed_raw_decision(context, session, opts) do
    decision_id = Ecto.UUID.generate()

    insert_request(
      context,
      session,
      %{
        "decision_id" => decision_id,
        "intent" => @intent,
        "requested_model" => @intent,
        "reason" => "declared_order",
        "candidates" => [stringify(@efficient), stringify(@capable)],
        "candidate_states" => [],
        "selected" => stringify(@efficient)
      },
      at: Keyword.fetch!(opts, :at),
      cost_usd: @efficient_usd
    )

    decision_id
  end

  defp stringify(%{backend: backend, model: model}),
    do: %{"backend" => backend, "model" => model}

  defp insert_request(%{key: key}, session, decision, opts) do
    unique = System.unique_integer([:positive])
    asserted_session = Keyword.get(opts, :asserted_session, session)
    derived_session = Keyword.get(opts, :derived_session, session)

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(Ecto.UUID.generate()),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: asserted_session,
        session_source: "client_header",
        derived_session_id: derived_session && Ecto.UUID.dump!(derived_session),
        derived_at: DateTime.utc_now(),
        resolved_model: @efficient.model,
        backend_id: @efficient.backend,
        ingress_dialect: "anthropic",
        status: "ok",
        requested_at:
          Keyword.get_lazy(opts, :requested_at, fn ->
            DateTime.add(DateTime.utc_now(), -Keyword.fetch!(opts, :at), :second)
          end),
        usage: %{"input_tokens" => 1_000, "output_tokens" => 100},
        cost_usd: Keyword.fetch!(opts, :cost_usd),
        request_class: "main",
        in_thread: true,
        unpriced: false,
        interrupted: false,
        policy_source: "test",
        routing_decision: decision,
        idempotency_key: :crypto.hash(:sha256, "eval-#{unique}"),
        chain_id: "eval-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "eval-row-#{unique}"),
        hash_version: 1,
        first_block_hash: :crypto.hash(:sha256, "eval-block-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])

    :ok
  end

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

  defp record_feedback(key, decision_id, outcome) do
    assert {:ok, :created} =
             RoutingFeedback.record(key, %{
               "decision_id" => decision_id,
               "outcome" => outcome
             })
  end

  # ADR-0085 decision 4's join: `gateway_requests.derived_session_id` is a
  # `sessions.id`, `labeled_sessions` carries one current label per session,
  # and the outcome is on the insight it points at.
  defp label_session(session, outcome) do
    insight = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all("session_insights", [
      %{
        id: Ecto.UUID.dump!(insight),
        session_key_hash: :crypto.hash(:sha256, session),
        purpose: "eval fixture",
        primary_activity: "implementing",
        primary_domain: "backend",
        archetype: "focused_build",
        outcome: outcome,
        keywords: [],
        turns_seen: 1,
        turns_total: 1,
        turns_labeled: 1,
        truncated: false,
        hard_products: 1,
        model_id: "m",
        backend_id: "b",
        taxonomy_version: "t",
        session_taxonomy_version: "s",
        digest_version: "d",
        inserted_at: now,
        updated_at: now
      }
    ])

    Repo.insert_all("labeled_sessions", [
      %{
        id: Ecto.UUID.dump!(Ecto.UUID.generate()),
        session_id: Ecto.UUID.dump!(session),
        session_insight_id: Ecto.UUID.dump!(insight),
        inserted_at: now
      }
    ])

    :ok
  end

  ## Bodies

  defp result_block(text) do
    %{
      "role" => "user",
      "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => text}]
    }
  end

  defp use_block(name) do
    %{
      "role" => "assistant",
      "content" => [%{"type" => "tool_use", "id" => "t", "name" => name, "input" => %{}}]
    }
  end

  defp error_loop do
    calls =
      Enum.flat_map(1..5, fn _ ->
        [use_block("Bash"), result_block("Traceback (most recent call last):\n  ValueError")]
      end)

    %{"model" => @intent, "messages" => calls}
  end

  defp edits_landing do
    %{
      "model" => @intent,
      "messages" => [
        use_block("Edit"),
        result_block("ok"),
        use_block("Edit"),
        result_block("====== 5 passed in 0.12s ======")
      ]
    }
  end
end
