defmodule Ixway.Gateway.Routing.Stage.ClassifierTest do
  # Pure arithmetic over a signal map.
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Routing.Stage.{Classifier, Signals}

  @hard Signals.hard()
  @critical Signals.critical()

  # The zero signal: nothing has happened yet, which is the state every
  # conversation starts in and the one the scorer has no opinion about.
  defp quiet(overrides \\ %{}) do
    Map.merge(
      %{
        severity: 0.0,
        no_error_streak: 0,
        tests_passed: false,
        compaction_seen: false,
        tool_results_seen: 0,
        turn_depth: 0,
        write_count: 0,
        edit_count: 0,
        read_count: 0,
        todowrite_count: 0,
        recent_write_count: 0,
        recent_edit_count: 0,
        recent_read_count: 0,
        recent_todowrite_count: 0
      },
      overrides
    )
  end

  describe "dimensions/1" do
    test "a shallow turn never spins or explores, however little it produces" do
      # Early no-write turns are normal exploration, not a stall: below the
      # depth floor both stall signals stay quiet.
      d = Classifier.dimensions(quiet(%{turn_depth: 7, recent_read_count: 1}))
      assert d.spinning == 0.0
      assert d.exploring == 0.0
    end

    test "a deep turn producing and investigating nothing is spinning" do
      d = Classifier.dimensions(quiet(%{turn_depth: 8}))
      assert d.spinning == 1.0
      assert d.exploring == 0.0
    end

    test "a deep turn reading or planning but not producing is exploring" do
      d = Classifier.dimensions(quiet(%{turn_depth: 12, recent_read_count: 2}))
      assert d.exploring == 1.0
      # The two partition the not-producing case, so they never double-count
      # on the same axis.
      assert d.spinning == 0.0
    end

    test "producing clears both stall signals" do
      d = Classifier.dimensions(quiet(%{turn_depth: 12, recent_edit_count: 1}))
      assert d.spinning == 0.0
      assert d.exploring == 0.0
    end

    test "production intensity is the share of recent ops that produced code" do
      d =
        Classifier.dimensions(
          quiet(%{recent_write_count: 1, recent_edit_count: 1, recent_read_count: 2})
        )

      assert d.production_intensity == 0.5

      # No recent ops at all is zero, not a division by zero.
      assert Classifier.dimensions(quiet()).production_intensity == 0.0
    end
  end

  describe "score/1" do
    test "the quiet signal scores zero and is certain of nothing" do
      assert %{score: +0.0, confidence: +0.0} = Classifier.score(quiet())
    end

    test "one full wrong signal scores about 0.46 — deliberately under 0.5" do
      # tanh(5 * 0.10 * (0.7/0.7)) = tanh(0.5) ≈ 0.4621. This number is the
      # whole reason 0.5 is the recommended threshold: a decisive escalation
      # needs corroboration, not one axis shouting.
      scored = Classifier.score(quiet(%{severity: @hard}))
      assert scored.score > 0.0
      assert_in_delta scored.confidence, 0.4621, 0.0005
      assert scored.confidence < 0.5
    end

    test "a second corroborating signal carries it past 0.5" do
      # tanh(5 * 0.10 * (1.0 + 1.0)) = tanh(1.0) ≈ 0.7616.
      scored = Classifier.score(quiet(%{severity: @hard, turn_depth: 9}))
      assert_in_delta scored.confidence, 0.7616, 0.0005
      assert scored.confidence > 0.5
    end

    test "production intensity pushes the score negative, toward efficient" do
      # tanh(5 * 0.10 * -1.0) = -tanh(0.5) ≈ -0.4621: the mirror of one full
      # wrong signal, on the other axis.
      scored = Classifier.score(quiet(%{recent_write_count: 2}))
      assert scored.score < 0.0
      assert_in_delta scored.score, -0.4621, 0.0005
    end

    test "the two axes subtract: production cancels an equal error signal" do
      scored = Classifier.score(quiet(%{severity: @hard, recent_write_count: 2}))
      assert_in_delta scored.score, 0.0, 0.0001
    end

    test "a soft error is a fraction of a signal unit, not a whole one" do
      # tanh(5 * 0.10 * (0.3/0.7)) = tanh(0.2143) ≈ 0.2110.
      assert_in_delta Classifier.score(quiet(%{severity: Signals.soft()})).confidence,
                      0.2110,
                      0.0005
    end
  end

  describe "pick/3" do
    test "a critical error overrides to capable regardless of the threshold" do
      for threshold <- [0.0, 0.5, 1.0] do
        assert %{tier: :capable, source: :critical_override, confidence: 1.0} =
                 Classifier.pick(quiet(%{severity: @critical}), :efficient_first, threshold)
      end
    end

    test "a compacted context overrides to capable too" do
      # Compaction wipes the accumulated signals, so a task that had escalated
      # would otherwise snap straight back to the efficient tier.
      assert %{tier: :capable, source: :critical_override} =
               Classifier.pick(quiet(%{compaction_seen: true}), :efficient_first, 0.5)
    end

    test "the escalation is checked before the settled-turn de-escalation" do
      settled_and_broken =
        quiet(%{severity: @critical, tests_passed: true, recent_write_count: 1})

      assert %{tier: :capable, source: :critical_override} =
               Classifier.pick(settled_and_broken, :efficient_first, 0.5)
    end

    test "a settled turn de-escalates to efficient without consulting the scorer" do
      # Tests passed, code was just written, nothing errored in the window.
      settled = quiet(%{tests_passed: true, recent_write_count: 1, severity: 0.0})

      # Upstream's `tests_passed` outcome is the neutral probability 0.5 with
      # no confidence attached, which derives to zero (`util/stage.rs`) — so
      # on this signed axis the verdict is 0.0/0.0. It is a rule firing, not
      # the scorer being certain, and the numbers are the port's contract.
      assert %{tier: :efficient, source: :signals, score: score, confidence: confidence} =
               Classifier.pick(settled, :capable_first, 1.0)

      assert score == 0.0
      assert confidence == 0.0
    end

    test "tests passing with no recent production is not a settled turn" do
      # It scores instead, and a lone tests_passed is not a scored signal at
      # all, so the turn falls open.
      assert %{source: :default_tier} =
               Classifier.pick(quiet(%{tests_passed: true}), :efficient_first, 0.5)
    end

    test "a confident scorer picks the tier and names the signals as the source" do
      assert %{tier: :capable, source: :signals} =
               Classifier.pick(quiet(%{severity: @hard, turn_depth: 9}), :efficient_first, 0.5)

      assert %{tier: :efficient, source: :signals} =
               Classifier.pick(quiet(%{recent_write_count: 2}), :capable_first, 0.3)
    end

    test "a score landing exactly on the threshold is ambiguous" do
      # The band is open, not closed: upstream moved off `confidence >=
      # threshold` on purpose, so the threshold has to be exceeded.
      signals = quiet(%{severity: @hard})
      threshold = Classifier.score(signals).confidence

      assert %{source: :default_tier} = Classifier.pick(signals, :efficient_first, threshold)
    end

    test "one signal alone does not clear the recommended threshold" do
      assert %{tier: :efficient, source: :default_tier} =
               Classifier.pick(quiet(%{severity: @hard}), :efficient_first, 0.5)
    end

    test "an undecided turn lands on the picker's default at zero confidence" do
      assert %{tier: :efficient, source: :default_tier, confidence: +0.0} =
               Classifier.pick(quiet(), :efficient_first, 0.5)

      assert %{tier: :capable, source: :default_tier, confidence: +0.0} =
               Classifier.pick(quiet(), :capable_first, 0.5)
    end

    test "the score is still recorded on a turn the picker decided" do
      # It is what an operator reads before moving the threshold, so a
      # fall-open must not report the signals as silent when they were not.
      verdict = Classifier.pick(quiet(%{severity: @hard}), :efficient_first, 0.5)
      assert_in_delta verdict.score, 0.4621, 0.0005
      assert verdict.confidence == 0.0
    end

    test "a zero threshold still leaves the truly neutral turn on the default" do
      assert %{source: :default_tier} = Classifier.pick(quiet(), :capable_first, 0.0)

      # But any signal at all now decides.
      assert %{tier: :capable, source: :signals} =
               Classifier.pick(quiet(%{severity: @hard}), :efficient_first, 0.0)
    end

    test "the picker names the tier an undecided turn falls back to" do
      assert Classifier.default_tier(:capable_first) == :capable
      assert Classifier.default_tier(:efficient_first) == :efficient
    end
  end
end
