defmodule Mix.Tasks.Ixway.Routing.EvalTest do
  @moduledoc """
  The task's argument reading, and only that.

  `eval_opts/1` is what is exercised rather than `run/1`: the task's own body
  switches Oban's queues off and boots the application, which a test cannot
  usefully repeat, and `Ixway.Observe.Routing.EvalTest` already drives the
  report itself.

  What is worth asserting here is the coercion. `--opt
  confidence_threshold=0.3` has to reach a strategy as the float `0.3`;
  arriving as `"0.3"` it would be refused by `Stage.validate_opts/1` — or
  worse, silently ignored by a strategy that reads its options with
  `Keyword.get/3` and a default.
  """

  use ExUnit.Case, async: true

  alias Mix.Tasks.Ixway.Routing.Eval, as: Task

  describe "eval_opts/1" do
    test "a float option arrives as a float" do
      assert opts = Task.eval_opts(intent: "ixway/auto", opt: "confidence_threshold=0.3")
      assert opts[:strategy_opts] == [confidence_threshold: 0.3]
      assert opts[:intent] == "ixway/auto"
    end

    test "an integer option arrives as an integer, not a float" do
      opts = Task.eval_opts(intent: "ixway/auto", opt: "recent_window=5")
      assert opts[:strategy_opts] == [recent_window: 5]
    end

    test "an enum option arrives as the atom the strategy matches on" do
      opts = Task.eval_opts(intent: "ixway/auto", opt: "picker=capable_first")
      assert opts[:strategy_opts] == [picker: :capable_first]
    end

    test "a boolean option arrives as a boolean" do
      opts = Task.eval_opts(intent: "ixway/auto", opt: "pin=false")
      assert opts[:strategy_opts] == [pin: false]
    end

    test "a value the atom table has never heard of stays a string" do
      # `route_id` is `External`'s, and it is a string by contract. Inventing
      # an atom for it would be both wrong and unbounded.
      opts = Task.eval_opts(intent: "ixway/auto", opt: "route_id=ixway-bench-auto-xyz")
      assert opts[:strategy_opts] == [route_id: "ixway-bench-auto-xyz"]
    end

    test "options repeat, in the order they were given" do
      opts =
        Task.eval_opts(
          intent: "ixway/auto",
          opt: "confidence_threshold=0.3",
          opt: "picker=capable_first"
        )

      assert opts[:strategy_opts] == [confidence_threshold: 0.3, picker: :capable_first]
    end

    test "no options is an empty list, never a missing key" do
      opts = Task.eval_opts(intent: "ixway/auto")
      assert opts[:strategy_opts] == []
      refute Keyword.has_key?(opts, :strategy)
      refute Keyword.has_key?(opts, :since)
    end

    test "--strategy resolves to the module" do
      opts = Task.eval_opts(intent: "ixway/auto", strategy: "Ixway.Gateway.Routing.Stage")
      assert opts[:strategy] == Ixway.Gateway.Routing.Stage
    end

    test "an unknown --strategy is refused without creating a module atom" do
      unknown = "Ixway.NoSuchStrategy#{System.unique_integer([:positive])}"

      assert_raise Mix.Error, ~r/names an unknown module/, fn ->
        Task.eval_opts(intent: "ixway/auto", strategy: unknown)
      end
    end

    test "--as is passed through as an intent name, not resolved to a module" do
      # It names an intent, and an intent name is a string on this surface —
      # `Ixway.Observe.Routing.Eval` is what asks the registry what strategy
      # it runs, because only the registry knows.
      opts = Task.eval_opts(intent: "ixway/auto", as: "ixway/classified")

      assert opts[:as] == "ixway/classified"
      refute Keyword.has_key?(Task.eval_opts(intent: "ixway/auto"), :as)
    end

    test "--waive-floor is passed through, and is absent rather than false when unasked" do
      # Absent, not `false`: the evaluator's own default is the recorded pool,
      # and a task that always spelled the default would make the flag look
      # like something the caller chose.
      assert Task.eval_opts(intent: "ixway/auto", waive_floor: true)[:waive_floor] == true
      refute Keyword.has_key?(Task.eval_opts(intent: "ixway/auto"), :waive_floor)
    end

    test "--exclude-session repeats without interpretation" do
      opts =
        Task.eval_opts(
          intent: "ixway/auto",
          exclude_session: "session-b",
          exclude_session: "session-a"
        )

      assert opts[:exclude_sessions] == ["session-b", "session-a"]
      assert Task.eval_opts(intent: "ixway/auto")[:exclude_sessions] == []
    end

    test "a duration --since is read relative to now" do
      opts = Task.eval_opts(intent: "ixway/auto", since: "3d")

      # Anchored off `DateTime.utc_now/0`, never a calendar literal: this is a
      # rolling window and a fixed date would age into a wrong assertion.
      seconds = DateTime.diff(DateTime.utc_now(), opts[:since])
      assert_in_delta seconds, 3 * 86_400, 5
    end

    test "hours and minutes are read too" do
      hours = Task.eval_opts(intent: "ixway/auto", since: "12h")
      assert_in_delta DateTime.diff(DateTime.utc_now(), hours[:since]), 12 * 3_600, 5

      minutes = Task.eval_opts(intent: "ixway/auto", since: "90m")
      assert_in_delta DateTime.diff(DateTime.utc_now(), minutes[:since]), 90 * 60, 5
    end

    test "an ISO 8601 --since is taken as the instant it is" do
      opts = Task.eval_opts(intent: "ixway/auto", since: "2026-01-02T03:04:05Z")
      assert opts[:since] == ~U[2026-01-02 03:04:05Z]
    end

    test "a --since that is neither is refused rather than guessed at" do
      assert_raise Mix.Error, ~r/duration or an ISO 8601/, fn ->
        Task.eval_opts(intent: "ixway/auto", since: "last tuesday")
      end
    end

    test "an --opt with no value is refused" do
      assert_raise Mix.Error, ~r/key=value/, fn ->
        Task.eval_opts(intent: "ixway/auto", opt: "confidence_threshold")
      end
    end

    test "an unknown option key is refused without creating an atom" do
      unknown = "option_#{System.unique_integer([:positive])}"

      assert_raise Mix.Error, ~r/unsupported --opt key/, fn ->
        Task.eval_opts(intent: "ixway/auto", opt: "#{unknown}=value")
      end
    end

    test "a missing --intent is refused" do
      assert_raise Mix.Error, ~r/--intent is required/, fn -> Task.eval_opts([]) end
    end
  end

  describe "parse_args!/1" do
    test "accepts repeatable --exclude-session values" do
      parsed =
        Task.parse_args!([
          "--intent",
          "ixway/auto",
          "--exclude-session",
          "session-b",
          "--exclude-session",
          "session-a"
        ])

      assert Keyword.get_values(parsed, :exclude_session) == ["session-b", "session-a"]
    end

    test "rejects positional and unsupported arguments before application start" do
      assert_raise Mix.Error, ~r/unexpected argument/, fn ->
        Task.parse_args!(["--intent", "ixway/auto", "extra"])
      end

      assert_raise Mix.Error, ~r/unsupported option/, fn ->
        Task.parse_args!(["--intent", "ixway/auto", "--jsoon"])
      end
    end
  end

  describe "text/1" do
    test "leads with the caveats, before any number" do
      text = Task.text(report())

      caveats = :binary.match(text, "Read this first")
      decisions = :binary.match(text, "Decisions:")

      assert elem(caveats, 0) < elem(decisions, 0)
      assert text =~ "Not causal"
    end

    test "names the unpriced exclusion rather than folding it into the total" do
      assert Task.text(report()) =~ "unpriced (excluded) 2"
    end

    test "says which callback the decisions went through" do
      assert Task.text(report()) =~ "through replay/4"
      assert Task.text(%{report() | replay_callback: false}) =~ "no replay/4 exported"
    end

    test "names the sessions a forecast could not be made for" do
      assert Task.text(report()) =~ "no_offline_forecast 1"
    end

    test "prints the reproducible exclusion and both agreement weightings" do
      text = Task.text(report())

      assert text =~ "Exclusions: 2 asserted session id(s), 7 decision(s): session-a, session-b"
      assert text =~ "Agreement with the dispatched target: 4/8 (50.0%)"

      assert text =~
               "Session-weighted agreement with the dispatched target: 60.0% across 2 session(s)"
    end

    test "states how many decisions each label source covers, and why the rest are uncovered" do
      text = Task.text(report())

      assert text =~ "Label coverage (of 8 replayed decisions):"
      assert text =~ "routing feedback 2"
      assert text =~ "session outcome 3"

      assert text =~
               "turn work products 4 (stored turn 3, inferred run 1; " <>
                 "turn not labeled 1, no turn placed 3)"
    end

    test "prints turn work products by side, with the decisions and turns behind each" do
      text = Task.text(report())

      assert text =~ "Turn work products (detector-backed), conditioned on agreement:"
      assert text =~ "agreed:    commit 1, no_product 2 (3 decision(s), 2 turn(s))"
      assert text =~ "disagreed: deployment 1 (1 decision(s), 1 turn(s))"
      assert text =~ "turns with decisions on both sides: 1"
    end

    test "a report with no corpus says nothing about one" do
      # Every strategy but the classifier. ADR-0091's corpus describes offline
      # forecasts, and a report that never looked one up has none to describe.
      refute Task.text(report()) =~ "Corpus:"
      refute Task.text(report()) =~ "judge:"
      refute Task.text(report()) =~ "--waive-floor"
    end
  end

  describe "text/1 for the classifier" do
    test "opens with the corpus the numbers have to be read against" do
      text = Task.text(classifier_report())

      corpus = :binary.match(text, "Corpus:")
      caveats = :binary.match(text, "Read this first")

      assert elem(corpus, 0) < elem(caveats, 0)
      assert text =~ "15 session(s) behind these decisions, 4 with an offline forecast"
      assert text =~ "no_turn 5, content_unavailable 6, not_forecast 0"
    end

    test "puts the judge's bill next to the saving it is claimed against" do
      assert Task.text(classifier_report()) =~ "judge: 4 forecast(s) used, cost $0.0100"
    end

    test "an unpriced judge call is stated as unpriced, never as free" do
      report =
        classifier_report()
        |> put_in([:cost, :forecast_cost_usd], nil)
        |> put_in([:cost, :forecast_unpriced], 2)

      text = Task.text(report)

      assert text =~ "cost unpriced (2 with no priced ledger row)"
      refute text =~ "cost $"
    end

    test "says how many decisions the waiver widened, and only when it was asked for" do
      assert Task.text(classifier_report()) =~ "Widened by --waive-floor: 3 decision(s)"

      recorded = %{classifier_report() | waive_floor: false}
      refute Task.text(recorded) =~ "Widened by --waive-floor"
    end
  end

  defp classifier_report do
    report()
    |> Map.merge(%{
      strategy: "Ixway.Gateway.Routing.Classifier",
      waive_floor: true,
      widened: 3,
      corpus: %{
        sessions: 15,
        with_forecast: 4,
        without_forecast: 11,
        no_turn: 5,
        content_unavailable: 6,
        not_forecast: 0
      }
    })
    |> put_in([:skipped, :no_offline_forecast], 11)
    |> Map.update!(:cost, fn cost ->
      Map.merge(cost, %{
        forecast_rows: 4,
        forecast_unpriced: 0,
        forecast_cost_usd: Decimal.new("0.0100")
      })
    end)
  end

  defp report do
    %{
      intent: "ixway/auto",
      strategy: "Ixway.Gateway.Routing.Stage",
      strategy_opts: [confidence_threshold: 0.3],
      replay_callback: true,
      waive_floor: false,
      since: ~U[2026-01-01 00:00:00Z],
      until: ~U[2026-01-08 00:00:00Z],
      decisions: 10,
      replayed: 8,
      widened: 0,
      exclusions: %{session_ids: ["session-a", "session-b"], decisions: 7},
      skipped: %{intent_missing: 1, not_replayable: 1, no_offline_forecast: 1, fallback: %{}},
      agreement_with_dispatched: %{count: 4, considered: 8, rate: 0.5},
      agreement_with_recorded_head: %{count: 8, considered: 8, rate: 1.0},
      session_weighted_agreement_with_dispatched: %{
        sessions: 2,
        count: 4,
        considered: 8,
        rate: 0.6
      },
      session_weighted_agreement_with_recorded_head: %{
        sessions: 2,
        count: 8,
        considered: 8,
        rate: 1.0
      },
      switches_per_session: %{sessions: 2, switches: 3},
      cost: %{
        priced: 6,
        unpriced: 2,
        recorded_usd: Decimal.new("1.00"),
        replayed_usd: Decimal.new("2.50"),
        delta_usd: Decimal.new("1.50")
      },
      outcomes: %{
        feedback: %{
          agree: %{"success" => 2, "failure" => 0, "partial" => 0},
          disagree: %{"success" => 0, "failure" => 1, "partial" => 0},
          unmatched: 1
        },
        session: %{
          agree: %{"delivered" => 1},
          disagree: %{"delivered" => 0}
        },
        work_products: %{
          agree: %{"commit" => 1, "deployment" => 0, "no_product" => 2},
          disagree: %{"commit" => 0, "deployment" => 1, "no_product" => 0},
          decisions: %{agree: 3, disagree: 1},
          turns: %{agree: 2, disagree: 1, mixed: 1}
        }
      },
      label_coverage: %{
        replayed: 8,
        feedback: 2,
        session: 3,
        work_products: %{
          labeled: 4,
          by_tier: %{stored: 3, ephemeral: 1},
          turn_unlabeled: 1,
          unplaced: 3
        }
      },
      caveats: Ixway.Observe.Routing.Eval.caveats()
    }
  end
end
