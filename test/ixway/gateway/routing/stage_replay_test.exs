defmodule Ixway.Gateway.Routing.StageReplayTest do
  @moduledoc """
  ADR-0085 decision 1's contract, asserted the only way that makes it a
  contract: **`replay/4` over this strategy's own `rank/3` replay, under the
  same opts, reproduces the same ranking and the same verdict** — on every
  fixture `Ixway.Gateway.Routing.StageTest` ranks, not on a chosen one.

  Two things about the harness are load-bearing.

  The recorded map is JSON round-tripped before it is handed back, because
  that is what the evaluator has: the replay lands in `routing_decision` as
  JSONB and comes out with string keys and no atoms. A `replay/4` that read
  `recorded.feature_values.severity` would pass a naive test and fail on
  every real row.

  And the context carries `parsed_body: nil`, because that is what the record
  can reconstruct. If `replay/4` ever quietly re-extracted signals from a
  body, every case here would score the zero signal and the escalating
  fixtures would stop escalating.

  `async: false` for `Ixway.Gateway.Routing.StageTest`'s reason: the settings
  layer these read through is process-global.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.Routing.Stage

  @frontier %{backend: "cloud", model: "claude-opus"}
  @standard %{backend: "local", model: "qwen3-coder:30b"}
  @unclassed %{backend: "spare", model: "mystery"}

  @opts [capable: :frontier, efficient: :standard]

  describe "replay/4 reproduces rank/3" do
    test "an error loop, which escalated on the signals" do
      assert_reproduces(error_loop(), [@standard, @frontier], two_tier_states(), @opts)
    end

    test "edits landing, which took the de-escalation shortcut" do
      assert_reproduces(edits_landing(), [@standard, @frontier], two_tier_states(), @opts)
    end

    test "an empty conversation, which fell open to the picker's default" do
      assert_reproduces(no_history(), [@standard, @frontier], two_tier_states(), @opts)
    end

    test "an empty conversation under the other picker" do
      assert_reproduces(
        no_history(),
        [@standard, @frontier],
        two_tier_states(),
        @opts ++ [picker: :capable_first]
      )
    end

    test "a critical error, which escalated ahead of the threshold" do
      assert_reproduces(
        critical(),
        [@standard, @frontier],
        two_tier_states(),
        @opts ++ [confidence_threshold: 1.0]
      )
    end

    test "a compacted context, which escalates on the rule and not the score" do
      assert_reproduces(compacted(), [@standard, @frontier], two_tier_states(), @opts)
    end

    test "a candidate in neither declared class, which ranks last" do
      states = two_tier_states() ++ [state(@unclassed, "light")]
      assert_reproduces(error_loop(), [@unclassed, @standard, @frontier], states, @opts)
    end

    test "a missing capable tier, which degrades" do
      assert_reproduces(error_loop(), [@standard], [state(@standard, "standard")], @opts)
    end

    test "a pool with neither declared class" do
      assert_reproduces(no_history(), [@unclassed], [state(@unclassed, "light")], @opts)
    end

    test "a widened recent_window, whose dimensions the record already carries" do
      body = older_error()

      assert_reproduces(body, [@standard, @frontier], two_tier_states(), @opts)

      assert_reproduces(
        body,
        [@standard, @frontier],
        two_tier_states(),
        @opts ++ [recent_window: 4]
      )
    end
  end

  describe "the replayed map" do
    test "is marked replayed, and carries the record's uncounted fields forward" do
      {_ordered, recorded} =
        ranked(error_loop(), [@standard, @frontier], two_tier_states(), @opts)

      assert {:ranked, _ordered, replay} =
               Stage.replay(recorded, context(two_tier_states()), [@standard, @frontier], @opts)

      assert replay.feature_values.replayed == true
      assert replay.strategy == "stage"
      assert replay.version == Stage.version()

      # `no_error_streak` and `tool_results_seen` are counted from a body
      # that is gone. Carried, never recomputed as zero.
      assert replay.feature_values.tool_results_seen ==
               recorded["feature_values"]["tool_results_seen"]

      assert replay.feature_values.no_error_streak ==
               recorded["feature_values"]["no_error_streak"]
    end

    test "survives JSON itself, so a replayed ranking is recordable" do
      {_ordered, recorded} =
        ranked(error_loop(), [@standard, @frontier], two_tier_states(), @opts)

      assert {:ranked, _ordered, replay} =
               Stage.replay(recorded, context(two_tier_states()), [@standard, @frontier], @opts)

      assert {:ok, encoded} = Jason.encode(replay)
      assert Jason.decode!(encoded)["feature_values"]["replayed"] == true
    end
  end

  describe "a threshold sweep is a replay, not a re-capture" do
    test "raising the threshold flips a signals verdict to the picker's default" do
      {ordered, recorded} = ranked(error_loop(), [@standard, @frontier], two_tier_states(), @opts)

      assert ordered == [@frontier, @standard]
      assert recorded["verdict"] == "capable"
      assert recorded["decision_source"] == "signals"

      assert {:ranked, swept, replay} =
               Stage.replay(
                 recorded,
                 context(two_tier_states()),
                 [@standard, @frontier],
                 @opts ++ [confidence_threshold: 0.9]
               )

      assert replay.verdict == :efficient
      assert replay.decision_source == :default_tier
      assert replay.feature_values.threshold == 0.9
      assert replay.feature_values.confidence == 0.0
      assert swept == [@standard, @frontier]
    end

    test "lowering it carries a sub-threshold turn onto the capable tier" do
      # One full hard-error signal scores ~0.46: under 0.5, over 0.1.
      body = %{
        "model" => "ixway/auto",
        "messages" => [result_block("Traceback (most recent call last):")]
      }

      {ordered, recorded} = ranked(body, [@standard, @frontier], two_tier_states(), @opts)
      assert ordered == [@standard, @frontier]

      assert {:ranked, [@frontier, @standard], replay} =
               Stage.replay(
                 recorded,
                 context(two_tier_states()),
                 [@standard, @frontier],
                 @opts ++ [confidence_threshold: 0.1]
               )

      assert replay.decision_source == :signals
      assert replay.verdict == :capable
    end
  end

  describe "a record it cannot re-derive from" do
    test "declines rather than scoring a zero signal" do
      assert Stage.replay(%{}, context(two_tier_states()), [@standard, @frontier], @opts) ==
               :fallback
    end

    test "declines on another strategy's replay" do
      declared = %{
        "strategy" => "declared",
        "version" => 1,
        "feature_values" => %{},
        "scores" => [],
        "verdict" => "declared_order",
        "fallback" => nil
      }

      assert Stage.replay(declared, context(two_tier_states()), [@standard, @frontier], @opts) ==
               :fallback
    end

    test "declines on a record missing one dimension" do
      {_ordered, recorded} =
        ranked(error_loop(), [@standard, @frontier], two_tier_states(), @opts)

      stripped = update_in(recorded["feature_values"], &Map.delete(&1, "spinning"))

      assert Stage.replay(stripped, context(two_tier_states()), [@standard, @frontier], @opts) ==
               :fallback
    end

    test "declines on the router's own fallback replay" do
      fallback = %{
        "strategy" => nil,
        "version" => nil,
        "feature_values" => %{},
        "scores" => [],
        "verdict" => nil,
        "fallback" => %{"kind" => "raised", "exception" => "ArgumentError"}
      }

      assert Stage.replay(fallback, context(two_tier_states()), [@standard, @frontier], @opts) ==
               :fallback
    end
  end

  ## Harness

  # Rank the body the way the request path does, then hand the replay back the
  # way the evaluator does — through JSON.
  defp ranked(body, candidates, states, opts) do
    assert {:ranked, ordered, replay} =
             Stage.rank(context(states, body), candidates, opts)

    {ordered, Jason.decode!(Jason.encode!(replay))}
  end

  defp assert_reproduces(body, candidates, states, opts) do
    {ordered, recorded} = ranked(body, candidates, states, opts)

    assert {:ranked, replayed, replay} =
             Stage.replay(recorded, context(states), candidates, opts)

    assert replayed == ordered
    assert to_string(replay.verdict) == recorded["verdict"]
    assert to_string(replay.decision_source) == recorded["decision_source"]
    assert replay.feature_values.score == recorded["feature_values"]["score"]
    assert replay.feature_values.confidence == recorded["feature_values"]["confidence"]

    assert replay.feature_values.degraded |> to_string() ==
             to_string(recorded["feature_values"]["degraded"])

    assert Enum.map(replay.scores, & &1.target) == Enum.map(recorded["scores"], &atomize/1)
  end

  defp atomize(%{"target" => %{"backend" => backend, "model" => model}}),
    do: %{backend: backend, model: model}

  defp state(%{backend: backend, model: model}, class) do
    %{"backend" => backend, "model" => model, "capability_class" => class, "known" => true}
  end

  defp two_tier_states, do: [state(@standard, "standard"), state(@frontier, "frontier")]

  # The evaluator's context: everything the record carries, and `nil` for the
  # body it deliberately does not.
  defp context(states, body \\ nil) do
    %{
      requested_model: "ixway/auto",
      intent: nil,
      constraints: %{},
      dialect: :anthropic,
      session_id: "s",
      request: %{},
      parsed_body: body,
      candidate_states: states,
      prices: fn -> %{} end
    }
  end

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

    %{"model" => "ixway/auto", "messages" => calls}
  end

  defp edits_landing do
    %{
      "model" => "ixway/auto",
      "messages" => [
        use_block("Edit"),
        result_block("ok"),
        use_block("Edit"),
        result_block("====== 5 passed in 0.12s ======")
      ]
    }
  end

  defp no_history do
    %{"model" => "ixway/auto", "messages" => [%{"role" => "user", "content" => "hi"}]}
  end

  defp critical do
    %{
      "model" => "ixway/auto",
      "messages" => [result_block("fatal: Out of memory: kill process 1234")]
    }
  end

  defp compacted do
    %{
      "model" => "ixway/auto",
      "messages" => [
        %{
          "role" => "user",
          "content" => "This session is being continued from a previous conversation that ran out"
        }
      ]
    }
  end

  defp older_error do
    %{
      "model" => "ixway/auto",
      "messages" => [
        result_block("Traceback (most recent call last):"),
        result_block("ok"),
        result_block("ok"),
        result_block("ok")
      ]
    }
  end
end
