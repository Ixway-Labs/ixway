defmodule Ixway.Gateway.Routing.StageTest do
  # The settings-override cases set process-global environment variables, so
  # this module cannot run alongside anything else.
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Routing.Stage

  @frontier %{backend: "cloud", model: "claude-opus"}
  @standard %{backend: "local", model: "qwen3-coder:30b"}
  @unclassed %{backend: "spare", model: "mystery"}

  @opts [capable: :frontier, efficient: :standard]

  defp state(%{backend: backend, model: model}, class) do
    %{"backend" => backend, "model" => model, "capability_class" => class, "known" => true}
  end

  defp context(body, states) do
    %{
      requested_model: "ixway/auto",
      intent: nil,
      constraints: %{},
      dialect: :anthropic,
      session_id: "s",
      request: %{},
      parsed_body: body,
      candidate_states: states,
      # Unforced by this strategy, and never forced here either: Stage ranks
      # on signals, not on price.
      prices: fn -> %{} end
    }
  end

  defp two_tier(body) do
    context(body, [state(@standard, "standard"), state(@frontier, "frontier")])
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

  # A run that is going badly: deep, nothing landing, and errors in the window.
  defp error_loop do
    calls =
      Enum.flat_map(1..5, fn _ ->
        [use_block("Bash"), result_block("Traceback (most recent call last):\n  ValueError")]
      end)

    %{"model" => "ixway/auto", "messages" => calls}
  end

  # A run that is going well: edits landing, tests green, nothing errored.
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

  describe "ranking" do
    test "an error loop ranks the capable tier first" do
      assert {:ranked, ordered, replay} =
               Stage.rank(two_tier(error_loop()), [@standard, @frontier], @opts)

      assert ordered == [@frontier, @standard]
      assert replay.verdict == :capable
      assert replay.decision_source == :signals
      assert replay.feature_values.severity == 0.7
      assert replay.feature_values.spinning == 1.0
      assert replay.feature_values.confidence > 0.5
    end

    test "edits landing rank the efficient tier first" do
      assert {:ranked, ordered, replay} =
               Stage.rank(two_tier(edits_landing()), [@standard, @frontier], @opts)

      assert ordered == [@standard, @frontier]
      assert replay.verdict == :efficient
      assert replay.decision_source == :signals
      assert replay.feature_values.tests_passed

      # The settled-turn shortcut carries upstream's neutral score and no
      # confidence, so the tiers it ranks are scored at zero rather than at
      # the ±1.0 a certain scorer would have produced.
      assert replay.feature_values.score == 0.0
      assert replay.feature_values.confidence == 0.0
      assert Enum.all?(replay.scores, &(&1.score == 0.0))
    end

    test "no history takes the picker's default, and the picker is an option" do
      body = %{"model" => "ixway/auto", "messages" => [%{"role" => "user", "content" => "hi"}]}

      assert {:ranked, [@standard, @frontier], replay} =
               Stage.rank(two_tier(body), [@standard, @frontier], @opts)

      assert replay.verdict == :efficient
      assert replay.decision_source == :default_tier
      assert replay.feature_values.confidence == 0.0
      assert replay.feature_values.tool_results_seen == 0

      assert {:ranked, [@frontier, @standard], capable_first} =
               Stage.rank(
                 two_tier(body),
                 [@standard, @frontier],
                 @opts ++ [picker: :capable_first]
               )

      assert capable_first.verdict == :capable
      assert capable_first.feature_values.picker == :capable_first
    end

    test "a critical error escalates whatever the threshold says" do
      body = %{
        "model" => "ixway/auto",
        "messages" => [result_block("fatal: Out of memory: kill process 1234")]
      }

      assert {:ranked, [@frontier, @standard], replay} =
               Stage.rank(
                 two_tier(body),
                 [@standard, @frontier],
                 @opts ++ [confidence_threshold: 1.0]
               )

      assert replay.decision_source == :critical_override
      assert replay.feature_values.confidence == 1.0
    end

    test "a candidate in neither declared class ranks last, and is never dropped" do
      states = [
        state(@standard, "standard"),
        state(@frontier, "frontier"),
        state(@unclassed, "light")
      ]

      candidates = [@unclassed, @standard, @frontier]

      assert {:ranked, ordered, replay} =
               Stage.rank(context(error_loop(), states), candidates, @opts)

      assert ordered == [@frontier, @standard, @unclassed]
      assert Enum.sort(ordered) == Enum.sort(candidates)
      assert replay.feature_values.unclassed_candidates == 1
      assert replay.feature_values.degraded == nil
    end

    test "a pair whose class was never described is unclassed rather than assumed" do
      states = [%{"backend" => "local", "model" => "qwen3-coder:30b", "known" => false}]

      assert {:ranked, [@standard], replay} = Stage.rank(context(nil, states), [@standard], @opts)
      assert replay.feature_values.unclassed_candidates == 1
    end

    test "a missing tier degrades to the other one and says so" do
      states = [state(@standard, "standard")]

      assert {:ranked, [@standard], replay} =
               Stage.rank(context(error_loop(), states), [@standard], @opts)

      # The signals still wanted the capable tier; there simply is not one.
      assert replay.verdict == :capable
      assert replay.feature_values.degraded == :no_capable_tier
      assert replay.feature_values.capable_candidates == 0
      assert replay.feature_values.efficient_candidates == 1
    end

    test "a pool with neither declared class still ranks, and names that" do
      states = [state(@unclassed, "light")]

      assert {:ranked, [@unclassed], replay} =
               Stage.rank(context(nil, states), [@unclassed], @opts)

      assert replay.feature_values.degraded == :no_declared_tier
    end
  end

  describe "the replay" do
    test "carries every feature the offline evaluator needs, and survives JSON" do
      assert {:ranked, _ordered, replay} =
               Stage.rank(two_tier(error_loop()), [@standard, @frontier], @opts)

      assert replay.strategy == "stage"
      assert replay.version == "switchyard-stage@cf958179"
      assert replay.fallback == nil

      assert MapSet.subset?(
               MapSet.new(~w(severity spinning exploring recent_production_intensity
                             no_error_streak tests_passed compaction_seen tool_results_seen
                             score confidence threshold picker)a),
               MapSet.new(Map.keys(replay.feature_values))
             )

      assert {:ok, encoded} = Jason.encode(replay)
      decoded = Jason.decode!(encoded)
      assert decoded["verdict"] == "capable"
      assert decoded["decision_source"] == "signals"
      assert decoded["feature_values"]["threshold"] == 0.5
      assert decoded["feature_values"]["picker"] == "efficient_first"
    end

    test "scores are signed on the scorer's axis: positive is capable" do
      assert {:ranked, _ordered, replay} =
               Stage.rank(
                 context(error_loop(), [
                   state(@standard, "standard"),
                   state(@frontier, "frontier"),
                   state(@unclassed, "light")
                 ]),
                 [@standard, @frontier, @unclassed],
                 @opts
               )

      assert [
               %{target: @frontier, score: capable},
               %{target: @standard, score: efficient},
               %{target: @unclassed, score: +0.0}
             ] = replay.scores

      assert capable > 0.0
      assert efficient == -capable
    end
  end

  describe "validate_opts/1" do
    test "the shipped defaults are valid" do
      assert Stage.validate_opts([]) == :ok
      assert Stage.validate_opts(@opts) == :ok
    end

    test "a threshold outside 0.0..1.0 is refused" do
      assert {:error, message} = Stage.validate_opts(confidence_threshold: 1.5)
      assert message =~ "confidence_threshold"

      assert {:error, _} = Stage.validate_opts(confidence_threshold: -0.1)
      assert {:error, _} = Stage.validate_opts(confidence_threshold: "0.5")
    end

    test "an unknown picker is refused" do
      assert {:error, message} = Stage.validate_opts(picker: :cheapest_first)
      assert message =~ "picker"
    end

    test "a stored topology's string picker is accepted and normalized" do
      assert :ok = Stage.validate_opts(picker: "capable_first")
      assert {:error, _} = Stage.validate_opts(picker: "cheapest_first")

      body = %{"model" => "ixway/auto", "messages" => [%{"role" => "user", "content" => "hi"}]}

      assert {:ranked, [@frontier, @standard], replay} =
               Stage.rank(
                 two_tier(body),
                 [@standard, @frontier],
                 @opts ++ [picker: "capable_first"]
               )

      assert replay.feature_values.picker == :capable_first
    end

    test "a class that is not one is refused, and so are two tiers naming the same class" do
      assert {:error, _} = Stage.validate_opts(capable: :enormous)
      assert {:error, message} = Stage.validate_opts(capable: :standard, efficient: :standard)
      assert message =~ "different classes"
    end

    test "a non-positive window and an unknown option are refused" do
      assert {:error, _} = Stage.validate_opts(recent_window: 0)
      assert {:error, message} = Stage.validate_opts(temperature: 0.7)
      assert message =~ "unknown option"
    end
  end

  describe "the recent_window option" do
    test "a wider window keeps an older error in view" do
      body = %{
        "model" => "ixway/auto",
        "messages" => [
          result_block("Traceback (most recent call last):"),
          result_block("ok"),
          result_block("ok"),
          result_block("ok")
        ]
      }

      assert {:ranked, _ordered, narrow} =
               Stage.rank(two_tier(body), [@standard, @frontier], @opts ++ [recent_window: 3])

      assert narrow.feature_values.severity == +0.0

      assert {:ranked, _ordered, wide} =
               Stage.rank(two_tier(body), [@standard, @frontier], @opts ++ [recent_window: 4])

      assert wide.feature_values.severity == 0.7
    end
  end

  describe "settings overrides" do
    setup do
      on_exit(fn ->
        System.delete_env("IXWAY_ROUTING_STAGE_THRESHOLD")
        System.delete_env("IXWAY_ROUTING_STAGE_PICKER")
      end)
    end

    test "the picker setting outranks what the intent declared" do
      body = %{"model" => "ixway/auto", "messages" => [%{"role" => "user", "content" => "hi"}]}

      System.put_env("IXWAY_ROUTING_STAGE_PICKER", "capable_first")

      assert {:ranked, [@frontier, @standard], replay} =
               Stage.rank(two_tier(body), [@standard, @frontier], @opts)

      assert replay.feature_values.picker == :capable_first
    end

    test "the threshold setting outranks what the intent declared" do
      # One full wrong signal scores ~0.46: under the intent's 0.5, over an
      # operator's 0.1.
      body = %{
        "model" => "ixway/auto",
        "messages" => [result_block("Traceback (most recent call last):")]
      }

      assert {:ranked, [@standard, @frontier], _} =
               Stage.rank(two_tier(body), [@standard, @frontier], @opts)

      System.put_env("IXWAY_ROUTING_STAGE_THRESHOLD", "0.1")

      assert {:ranked, [@frontier, @standard], replay} =
               Stage.rank(two_tier(body), [@standard, @frontier], @opts)

      assert replay.feature_values.threshold == 0.1
    end

    test "a malformed environment value loses to the intent's option and never raises" do
      System.put_env("IXWAY_ROUTING_STAGE_THRESHOLD", "very confident")
      System.put_env("IXWAY_ROUTING_STAGE_PICKER", "yes")

      body = %{"model" => "ixway/auto", "messages" => [%{"role" => "user", "content" => "hi"}]}

      assert {:ranked, [@standard, @frontier], replay} =
               Stage.rank(two_tier(body), [@standard, @frontier], @opts)

      assert replay.feature_values.threshold == 0.5
      assert replay.feature_values.picker == :efficient_first
    end
  end
end
