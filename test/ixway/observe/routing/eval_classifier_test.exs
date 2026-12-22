defmodule Ixway.Observe.Routing.EvalClassifierTest do
  @moduledoc """
  ADR-0091: the classifier evaluated over decisions it never ranked, and over
  the pool ADR-0083's floor took away.

  The decisions here are written by hand rather than through
  `Ixway.Gateway.Router.route/2`, which `Ixway.Observe.Routing.EvalTest`
  rightly prefers. What is under test is the *shape the floor left behind* —
  one candidate, one `capability_class` exclusion naming the requested model's
  class, and a `strategy` map belonging to somebody else — and reproducing
  that through the router would mean configuring a second intent, a requested
  model and a capability table just to arrive at a record this states in six
  lines.

  `async: false`: it reloads the gateway registry and loads judge documents
  into `:persistent_term`, both node-global.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Gateway.Routing.Classifier
  alias Ixway.Gateway.Routing.Classifier.{Ask, Client, Document}
  alias Ixway.Observe.Routing.Classifier.Forecasts
  alias Ixway.Observe.Routing.Eval
  alias Ixway.Operator.Settings

  @efficient %{backend: "local-a", model: "llama-3-8b"}
  @capable %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}

  @intent "ixway/classifier-eval"

  # The intent that actually ran last week's traffic. It runs `Stage`, which
  # is the ordinary case and the whole reason `:as` exists.
  @stage_intent "ixway/stage-eval"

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
    {:ok, key, _token} = Keys.create_key(%{name: "cls-#{System.unique_integer([:positive])}"})

    tmp = Path.join(System.tmp_dir!(), "eval-cls-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    prompt = Path.join(tmp, "prompt.md")
    card = Path.join(tmp, "card.md")
    File.write!(prompt, "forecast p_solve")
    File.write!(card, "the card")

    original = Application.fetch_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: @backends,
      declared_capabilities: @capabilities,
      intents: [
        %{
          name: @intent,
          capability: :standard,
          targets: [@efficient, @capable],
          strategy:
            {Classifier,
             [
               model: "judge-model",
               prompt_file: prompt,
               card_file: card,
               client: Client.Stub,
               call: :deferred
             ]},
          mode: :shadow,
          pin: false
        },
        %{
          name: @stage_intent,
          capability: :standard,
          targets: [@efficient, @capable],
          strategy: {Ixway.Gateway.Routing.Stage, [capable: :frontier, efficient: :standard]},
          mode: :shadow,
          pin: false
        }
      ]
    )

    :ok = Registry.reload()

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
      Document.forget(prompt)
      Document.forget(card)
      File.rm_rf!(tmp)
    end)

    %{
      key: key,
      key_of: %{
        intent: @intent,
        prompt_revision: Document.revision("forecast p_solve"),
        card_revision: Document.revision("the card"),
        model: "judge-model",
        ask_revision: Ask.ask_revision()
      }
    }
  end

  describe "an offline forecast for a decision the classifier never ranked" do
    test "is replayed, and its p_solve is what ranks", ctx do
      seed_decision(ctx, "s-1", waived_floor())
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.replayed == 1
      assert report.skipped.no_offline_forecast == 0
      # 0.9 clears the 0.5 default, so the efficient tier heads the ranking
      # and disagrees with the capable tier that was dispatched. That is only
      # reachable if the number came off the stored forecast.
      assert report.agreement_with_dispatched == %{count: 0, considered: 1, rate: 0.0}
      assert report.cost.forecast_rows == 1
    end

    test "a low forecast keeps the capable tier at the head", ctx do
      seed_decision(ctx, "s-1", waived_floor())
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.1})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.replayed == 1
      # The capable tier is what was dispatched, so a capable head agrees.
      assert report.agreement_with_dispatched.count == 1
    end

    test "the map handed to the strategy says the forecast was made offline", ctx do
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9})
      forecast = Forecasts.for_sessions(ctx.key_of, ["s-1"]) |> Map.fetch!("s-1")

      assert Forecasts.replay_map(forecast, 0.5) == %{
               "feature_values" => %{
                 "p_solve" => 0.9,
                 "source" => "offline",
                 "threshold" => 0.5,
                 "ask_revision" => Ask.ask_revision()
               }
             }
    end

    test "a session with no forecast is counted under its own reason", ctx do
      seed_decision(ctx, "s-1", waived_floor())

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.replayed == 0
      assert report.skipped.no_offline_forecast == 1
      assert report.skipped.not_replayable == 0
      assert report.skipped.fallback == %{}
    end

    test "a forecast under a different card revision is a miss, not a match", ctx do
      seed_decision(ctx, "s-1", waived_floor())
      Forecasts.put(%{ctx.key_of | card_revision: "sha256:someone-elses"}, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.skipped.no_offline_forecast == 1
      assert report.replayed == 0
    end

    test "a forecast under the previous ask revision is a miss, not a match", ctx do
      seed_decision(ctx, "s-1", waived_floor())
      Forecasts.put(%{ctx.key_of | ask_revision: "ask@1"}, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.skipped.no_offline_forecast == 1
      assert report.replayed == 0
    end

    test "a record carrying the classifier's own replay is untouched", ctx do
      # A decision the classifier itself ranked already carries `p_solve`.
      # ADR-0091 decision 2 fills a gap; it must not overwrite a record.
      seed_decision(ctx, "s-1", Map.merge(waived_floor(), recorded_classifier_replay(0.1)))
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.replayed == 1
      # The record's own 0.1 loses to the threshold and keeps the capable tier
      # at the head. Had the offline 0.9 been used instead, this would agree
      # with nothing.
      assert report.agreement_with_dispatched.count == 1
      refute Map.has_key?(report.cost, :forecast_cost_usd)
    end
  end

  describe "--waive-floor" do
    test "re-admits the floor's exclusion, and the classifier can then choose it", ctx do
      seed_decision(ctx, "s-1", waived_floor())
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.widened == 1
      assert report.waive_floor
      assert report.replayed == 1
      # The whole point: the efficient tier is choosable again, so a forecast
      # above the threshold moves the head off what was dispatched.
      assert report.agreement_with_dispatched.count == 0
    end

    test "off by default, the pool has one tier and the classifier can only agree", ctx do
      seed_decision(ctx, "s-1", waived_floor())
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent)

      assert report.widened == 0
      refute report.waive_floor
      # `decide/5` records `tier_not_in_candidates` and still ranks declared
      # order, so the decision is replayed — and the head can only be the one
      # candidate the floor left. That is the floor being measured rather than
      # the strategy, which is what ADR-0091 decision 3 exists to fix.
      assert report.replayed == 1
      assert report.agreement_with_dispatched.count == 1
    end

    test "a residency exclusion is not the floor and stays out", ctx do
      seed_decision(ctx, "s-1", residency_excluded())
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.widened == 0
      assert report.agreement_with_dispatched.count == 1
    end

    test "a capability_class exclusion for some other class stays out too", ctx do
      decision = waived_floor()

      excluded = [
        %{"target" => stringify(@efficient), "reason" => "capability_class", "detail" => "light"}
      ]

      seed_decision(ctx, "s-1", %{decision | "excluded" => excluded})
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.widened == 0
    end
  end

  describe "the judge's bill" do
    test "sums the ledger cost of the forecasts the run used", ctx do
      seed_decision(ctx, "s-1", waived_floor())
      seed_decision(ctx, "s-2", waived_floor())

      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9, judge_request_id: judge(ctx, "0.0004")})
      Forecasts.put(ctx.key_of, "s-2", %{p_solve: 0.9, judge_request_id: judge(ctx, "0.0006")})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.cost.forecast_rows == 2
      assert report.cost.forecast_unpriced == 0
      assert Decimal.equal?(report.cost.forecast_cost_usd, Decimal.new("0.0010"))
    end

    test "goes nil, not smaller, when one forecast cannot be priced", ctx do
      seed_decision(ctx, "s-1", waived_floor())
      seed_decision(ctx, "s-2", waived_floor())

      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9, judge_request_id: judge(ctx, "0.0004")})
      Forecasts.put(ctx.key_of, "s-2", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.cost.forecast_rows == 2
      assert report.cost.forecast_unpriced == 1
      assert report.cost.forecast_cost_usd == nil
    end

    test "a forecast read by two decisions of one session is billed once", ctx do
      seed_decision(ctx, "s-1", waived_floor(), at: 300)
      seed_decision(ctx, "s-1", waived_floor(), at: 200)
      Forecasts.put(ctx.key_of, "s-1", %{p_solve: 0.9, judge_request_id: judge(ctx, "0.0004")})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.decisions == 2
      assert report.cost.forecast_rows == 1
    end
  end

  describe "evaluating one intent's decisions as another intent's strategy" do
    test "the forecast key resolves through :as when the evaluated intent runs Stage", ctx do
      # The real shape: `ixway/auto` ran `Stage` all week, and the classifier
      # configuration under consideration lives on a different intent. The
      # forecast rows are keyed by the *evaluated* intent, which is what
      # `mix ixway.classifier.forecast --intent` writes.
      seed_decision(ctx, "s-1", ran_under_stage())
      Forecasts.put(%{ctx.key_of | intent: @stage_intent}, "s-1", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @stage_intent, as: @intent, waive_floor: true)

      assert report.strategy == inspect(Classifier)
      assert report.replayed == 1
      assert report.skipped.no_offline_forecast == 0
      assert report.cost.forecast_rows == 1
      # 0.9 puts the re-admitted efficient tier at the head, away from the
      # capable tier that was dispatched.
      assert report.agreement_with_dispatched.count == 0
    end

    test "without :as the classifier gets Stage's empty base and no key resolves", ctx do
      # ADR-0085 decision 2 refuses to hand one strategy's options to another,
      # so `--strategy` alone leaves the classifier with no judge model and no
      # document revisions — and a forecast that exists cannot be found.
      seed_decision(ctx, "s-1", ran_under_stage())
      Forecasts.put(%{ctx.key_of | intent: @stage_intent}, "s-1", %{p_solve: 0.9})

      assert {:ok, report} =
               Eval.run(intent: @stage_intent, strategy: Classifier, waive_floor: true)

      assert report.replayed == 0
      # No key resolves, so no forecast is *looked up* — which is a different
      # finding from one that was looked up and missing. The decision reads as
      # the plain `not_replayable` ADR-0085 already had, and the absent corpus
      # is what says the offline tier never ran at all.
      assert report.skipped.not_replayable == 1
      assert report.skipped.no_offline_forecast == 0
      refute Map.has_key?(report, :corpus)
    end

    test ":as naming no configured intent is refused by name", ctx do
      seed_decision(ctx, "s-1", ran_under_stage())

      assert Eval.run(intent: @stage_intent, as: "ixway/nowhere") ==
               {:error, {:unknown_as_intent, "ixway/nowhere"}}
    end

    test "a :strategy naming a different module than :as is refused, not silently resolved",
         ctx do
      seed_decision(ctx, "s-1", ran_under_stage())

      assert Eval.run(
               intent: @stage_intent,
               as: @intent,
               strategy: Ixway.Gateway.Routing.Stage
             ) ==
               {:error, {:strategy_mismatch, @intent, Classifier, Ixway.Gateway.Routing.Stage}}
    end

    test "a :strategy restating what :as already says is accepted", ctx do
      seed_decision(ctx, "s-1", ran_under_stage())
      Forecasts.put(%{ctx.key_of | intent: @stage_intent}, "s-1", %{p_solve: 0.9})

      assert {:ok, report} =
               Eval.run(intent: @stage_intent, as: @intent, strategy: Classifier)

      assert report.replayed == 1
    end

    test ":opt still merges over what :as supplies", ctx do
      seed_decision(ctx, "s-1", ran_under_stage())
      Forecasts.put(%{ctx.key_of | intent: @stage_intent}, "s-1", %{p_solve: 0.9})

      # A threshold above the forecast flips the verdict to the capable tier,
      # which is what was dispatched — so the override reached `decide/6`.
      assert {:ok, report} =
               Eval.run(
                 intent: @stage_intent,
                 as: @intent,
                 strategy_opts: [threshold: 0.95],
                 waive_floor: true
               )

      assert report.replayed == 1
      assert report.agreement_with_dispatched.count == 1
      # The judge model and the documents still came from `:as`, so the
      # forecast was found at all.
      assert report.cost.forecast_rows == 1
    end

    test "an offline threshold sweep is not overridden by the live setting", ctx do
      on_exit(fn -> Settings.reset("routing.classifier.threshold", nil, "test") end)
      assert {:ok, _} = Settings.put("routing.classifier.threshold", 0.1, nil, "test")

      seed_decision(ctx, "s-1", ran_under_stage())
      Forecasts.put(%{ctx.key_of | intent: @stage_intent}, "s-1", %{p_solve: 0.9})

      assert {:ok, report} =
               Eval.run(
                 intent: @stage_intent,
                 as: @intent,
                 strategy_opts: [threshold: 0.95],
                 waive_floor: true
               )

      # 0.9 clears the live 0.1 but not the explicit offline 0.95. The
      # capable target was dispatched, so agreement proves the sweep won.
      assert report.agreement_with_dispatched.count == 1
    end
  end

  describe "the corpus" do
    test "states the sessions behind the decisions and why each was not forecast", ctx do
      seed_decision(ctx, "s-held", waived_floor())
      seed_decision(ctx, "s-missing", waived_floor())
      Forecasts.put(ctx.key_of, "s-held", %{p_solve: 0.9})

      assert {:ok, report} = Eval.run(intent: @intent, waive_floor: true)

      assert report.corpus.sessions == 2
      assert report.corpus.with_forecast == 1
      assert report.corpus.without_forecast == 1
      # Neither session accreted a thread, so the one without a forecast could
      # not have been given one.
      assert report.corpus.no_turn == 1
      assert report.corpus.content_unavailable == 0
      assert report.corpus.not_forecast == 0
    end
  end

  ## Fixture

  # The shape ADR-0083's floor left on every frontier request: one candidate,
  # and the efficient tier recorded as excluded by the requested model's own
  # class.
  defp waived_floor do
    %{
      "intent" => @intent,
      "requested_model" => "claude-3-5-haiku-20241022",
      "reason" => "declared_order",
      "constraints" => %{
        "capability" => "frontier",
        "capability_source" => "requested_model",
        "required_capabilities" => []
      },
      "candidates" => [stringify(@capable)],
      "candidate_states" => [
        Map.merge(stringify(@capable), %{"capability_class" => "frontier", "known" => true})
      ],
      "excluded" => [
        %{
          "target" => stringify(@efficient),
          "reason" => "capability_class",
          "detail" => "frontier"
        }
      ],
      "selected" => stringify(@capable)
    }
  end

  # The same floor-filtered shape, recorded on the intent that ran `Stage`.
  defp ran_under_stage, do: %{waived_floor() | "intent" => @stage_intent}

  defp residency_excluded do
    %{
      waived_floor()
      | "excluded" => [
          %{"target" => stringify(@efficient), "reason" => "residency_local_only"}
        ]
    }
  end

  defp recorded_classifier_replay(p_solve) do
    %{
      "strategy" => %{
        "module" => inspect(Classifier),
        "mode" => "shadow",
        "ranked" => [stringify(@capable)],
        "agrees" => true,
        "replay" => %{
          "strategy" => "classifier",
          "feature_values" => %{"p_solve" => p_solve, "source" => "deferred"}
        }
      }
    }
  end

  defp stringify(%{backend: backend, model: model}),
    do: %{"backend" => backend, "model" => model}

  defp seed_decision(ctx, session_key, decision, opts \\ []) do
    decision_id = Ecto.UUID.generate()
    unique = System.unique_integer([:positive])
    derived = seed_derived_session()

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(Ecto.UUID.generate()),
        virtual_key_id: Ecto.UUID.dump!(ctx.key.id),
        session_id: session_key,
        session_source: "client_header",
        derived_session_id: Ecto.UUID.dump!(derived),
        resolved_model: @capable.model,
        backend_id: @capable.backend,
        ingress_dialect: "anthropic",
        status: "ok",
        requested_at: DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :at, 100), :second),
        usage: %{"input_tokens" => 1_000, "output_tokens" => 100},
        request_class: "main",
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        routing_decision: Map.put(decision, "decision_id", decision_id),
        idempotency_key: :crypto.hash(:sha256, "cls-#{unique}"),
        chain_id: "cls-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "cls-row-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])

    decision_id
  end

  defp seed_derived_session do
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

  defp judge(ctx, cost) do
    id = Ecto.UUID.generate()
    unique = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(ctx.key.id),
        status: "ok",
        requested_at: DateTime.utc_now(),
        cost_usd: Decimal.new(cost),
        request_class: "ixway_routing",
        unpriced: false,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "judge-#{unique}"),
        chain_id: "judge-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "judge-row-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])

    id
  end
end
