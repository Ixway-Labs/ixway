defmodule Ixway.Gateway.Routing.CapabilityTest do
  @moduledoc """
  ADR-0084 decision 7: the strategy gates declared order rather than ranking
  on score, and stands aside loudly rather than guessing.

  `async: false`: reads and writes `Ixway.Gateway.CapabilityScores`' node-global
  ETS table.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.CapabilityScores
  alias Ixway.Gateway.Routing.Capability

  # Declared cheapest first, which is what the API guide's worked example does
  # and what makes "the cheapest adequate target" the thing a ranking
  # dispatches.
  @cheap %{backend: "local", model: "qwen3-coder:30b"}
  @dear %{backend: "cloud", model: "claude-opus-5"}

  @declared [@cheap, @dear]

  @opts [task_class: :code_repair]

  setup do
    CapabilityScores.ensure_table()
    CapabilityScores.reset()
    on_exit(&CapabilityScores.reset/0)
    :ok
  end

  describe "ranking" do
    test "an adequate cheap tier keeps declared order and says so" do
      scores(%{@cheap => 0.8, @dear => 0.95})

      assert {:ranked, ordered, replay} = Capability.rank(context(), @declared, @opts)

      assert ordered == [@cheap, @dear]
      assert replay.verdict == :adequate_first
      assert replay.strategy == "capability"
      assert replay.version == "capability@1"
      assert replay.fallback == nil
    end

    test "an inadequate cheap tier is an escalation the table caused" do
      scores(%{@cheap => 0.2, @dear => 0.95})

      assert {:ranked, [@dear, @cheap], replay} = Capability.rank(context(), @declared, @opts)

      assert replay.verdict == :adequate_first
      assert replay.feature_values.adequate == ["cloud:claude-opus-5"]
      assert replay.feature_values.inadequate == ["local:qwen3-coder:30b"]
    end

    test "the ranking never drops or duplicates a candidate" do
      scores(%{@cheap => 0.2, @dear => 0.95})

      assert {:ranked, ordered, _replay} = Capability.rank(context(), @declared, @opts)
      assert Enum.sort(ordered) == Enum.sort(@declared)
    end

    test "adequate candidates keep their declared order among themselves" do
      third = %{backend: "cloud", model: "claude-sonnet-5"}
      scores(%{@cheap => 0.9, @dear => 0.95, third => 0.85})

      assert {:ranked, ordered, _replay} =
               Capability.rank(context(), [@cheap, third, @dear], @opts)

      # Score order would be dear, cheap, third. Declared order is what wins.
      assert ordered == [@cheap, third, @dear]
    end

    test "every candidate below the floor ranks declared order with a verdict" do
      # Not a decline: declared order is already the answer, and recording
      # `:none_adequate` is what tells an operator their floor is above their
      # whole pool rather than that the strategy never ran.
      scores(%{@cheap => 0.1, @dear => 0.2})

      assert {:ranked, [@cheap, @dear], replay} = Capability.rank(context(), @declared, @opts)

      assert replay.verdict == :none_adequate
      assert replay.feature_values.adequate == []
      assert length(replay.feature_values.inadequate) == 2
    end

    test "a floor an operator raised moves the boundary" do
      scores(%{@cheap => 0.6, @dear => 0.95})

      assert {:ranked, [@cheap, @dear], _} = Capability.rank(context(), @declared, @opts)

      assert {:ranked, [@dear, @cheap], replay} =
               Capability.rank(context(), @declared, @opts ++ [min_score_pct: 0.7])

      assert replay.feature_values.min_score_pct == 0.7
    end

    test "min_confidence excludes a model the table is not sure about" do
      scores(%{@cheap => 0.9, @dear => 0.95})
      put(@cheap, 0.9, confidence: :low)

      assert {:ranked, [@dear, @cheap], _replay} =
               Capability.rank(context(), @declared, @opts ++ [min_confidence: :medium])
    end
  end

  describe "the replay map" do
    test "carries per-target percentiles, the level, and how stale the pool is" do
      old = DateTime.add(DateTime.utc_now(), -90, :day)
      put(@cheap, 0.8, as_of: old, n_sources: 2, sample_n: 500)
      put(@dear, 0.95)

      assert {:ranked, _ordered, replay} = Capability.rank(context(), @declared, @opts)

      assert replay.feature_values.task_class == :code_repair
      assert replay.feature_values.complexity_level == :routine
      assert replay.feature_values.min_confidence == :low
      # The oldest input behind any candidate — the pool is only as current as
      # its stalest member.
      assert replay.feature_values.as_of == DateTime.to_iso8601(old)

      assert Enum.sort_by(replay.scores, & &1.score) == [
               %{target: @cheap, score: 0.8},
               %{target: @dear, score: 0.95}
             ]
    end

    test "stratified is false when any candidate fell back to the aggregate" do
      put(@cheap, 0.8, stratified: true, level: "routine")
      put(@dear, 0.95, level: "unstratified")

      assert {:ranked, _ordered, replay} = Capability.rank(context(), @declared, @opts)
      refute replay.feature_values.stratified
    end

    test "stratified is true only when every candidate had this level measured" do
      put(@cheap, 0.8, stratified: true, level: "routine")
      put(@dear, 0.95, stratified: true, level: "routine")

      assert {:ranked, _ordered, replay} = Capability.rank(context(), @declared, @opts)
      assert replay.feature_values.stratified
    end

    test "survives a JSON round trip, which is what makes it replayable" do
      scores(%{@cheap => 0.8, @dear => 0.95})

      assert {:ranked, _ordered, replay} = Capability.rank(context(), @declared, @opts)
      assert {:ok, encoded} = Jason.encode(replay)
      assert {:ok, decoded} = Jason.decode(encoded)
      assert decoded["verdict"] == "adequate_first"
    end
  end

  describe "standing aside" do
    test "one unscored candidate declines for the whole pool" do
      # Ordering the candidates the table can speak for around the one it
      # cannot is a silent downgrade of the unknown.
      put(@cheap, 0.9)

      assert Capability.rank(context(), @declared, @opts) == :fallback
    end

    test "an absent table declines" do
      assert Capability.rank(context(), @declared, @opts) == :fallback
    end

    test "an unconfigured task class declines rather than raising on the request path" do
      scores(%{@cheap => 0.8, @dear => 0.95})

      assert Capability.rank(context(), @declared, task_class: :not_a_class) == :fallback
      assert Capability.rank(context(), @declared, []) == :fallback
    end
  end

  describe "the unstratified fallback reaches the ranking" do
    test "a level with no rows reads the aggregate at one notch less confidence" do
      put(@cheap, 0.8, level: "unstratified", confidence: :medium)
      put(@dear, 0.95, level: "unstratified", confidence: :medium)

      # `:low` (the default) still admits a downgraded `:medium`.
      assert {:ranked, [@cheap, @dear], replay} =
               Capability.rank(context(), @declared, @opts ++ [complexity_level: :deep])

      refute replay.feature_values.stratified

      # `:medium` does not: the downgrade is what the floor is for.
      assert {:ranked, _, replay} =
               Capability.rank(
                 context(),
                 @declared,
                 @opts ++ [complexity_level: :deep, min_confidence: :medium]
               )

      assert replay.verdict == :none_adequate
    end
  end

  describe "validate_opts/1" do
    test "accepts the six work classes" do
      for class <- Capability.work_classes() do
        assert Capability.validate_opts(task_class: class) == :ok
      end
    end

    test "requires a task class" do
      assert {:error, message} = Capability.validate_opts([])
      assert message =~ "task_class is required"
    end

    test "refuses instruction_following, and says why" do
      assert {:error, message} = Capability.validate_opts(task_class: :instruction_following)
      assert message =~ "gate, not a kind of work"
    end

    test "refuses an unknown task class" do
      assert {:error, message} = Capability.validate_opts(task_class: :vibes)
      assert message =~ "task_class must be one of"
    end

    test "refuses an unknown complexity level, and unstratified is not declarable" do
      assert {:error, message} =
               Capability.validate_opts(task_class: :code_repair, complexity_level: :epic)

      assert message =~ "complexity_level must be one of"

      assert {:error, _} =
               Capability.validate_opts(task_class: :code_repair, complexity_level: :unstratified)
    end

    test "accepts a level round-tripped through a stored topology as a string" do
      assert Capability.validate_opts(task_class: "code_repair", complexity_level: "deep") == :ok
    end

    test "refuses a floor outside 0..1" do
      assert {:error, message} =
               Capability.validate_opts(task_class: :code_repair, min_score_pct: 1.5)

      assert message =~ "min_score_pct"
    end

    test "refuses an unknown confidence" do
      assert {:error, message} =
               Capability.validate_opts(task_class: :code_repair, min_confidence: :vibes)

      assert message =~ "min_confidence"
    end

    test "refuses an unknown option rather than ignoring it" do
      assert {:error, message} =
               Capability.validate_opts(task_class: :code_repair, threshold: 0.5)

      assert message =~ "unknown option"
    end

    test "refuses anything that is not a keyword list" do
      assert {:error, _} = Capability.validate_opts(%{task_class: :code_repair})
    end
  end

  describe "replay/4" do
    test "reproduces its own rank/3 verdict against the same table" do
      scores(%{@cheap => 0.2, @dear => 0.95})

      assert {:ranked, ordered, replay} = Capability.rank(context(), @declared, @opts)
      recorded = replay |> Jason.encode!() |> Jason.decode!()

      assert {:ranked, ^ordered, replayed} =
               Capability.replay(recorded, context(), @declared, @opts)

      assert replayed.verdict == replay.verdict
      assert replayed.feature_values.adequate == replay.feature_values.adequate
    end

    test "reads the current table, which is the point of replaying at all" do
      scores(%{@cheap => 0.2, @dear => 0.95})
      assert {:ranked, [@dear, @cheap], replay} = Capability.rank(context(), @declared, @opts)
      recorded = replay |> Jason.encode!() |> Jason.decode!()

      # A later seed lifts the cheap tier over the floor.
      scores(%{@cheap => 0.8, @dear => 0.95})

      assert {:ranked, [@cheap, @dear], _replayed} =
               Capability.replay(recorded, context(), @declared, @opts)
    end

    test "recovers the class and level from the record when the evaluator omits them" do
      scores(%{@cheap => 0.8, @dear => 0.95}, class: "prose_docs", level: "deep")

      assert {:ranked, _ordered, replay} =
               Capability.rank(context(), @declared,
                 task_class: :prose_docs,
                 complexity_level: :deep
               )

      recorded = replay |> Jason.encode!() |> Jason.decode!()

      assert {:ranked, _ordered, replayed} =
               Capability.replay(recorded, context(), @declared, [])

      assert replayed.feature_values.task_class == :prose_docs
      assert replayed.feature_values.complexity_level == :deep
    end

    test "the evaluator's own opts win, which is what makes a sweep a sweep" do
      scores(%{@cheap => 0.6, @dear => 0.95})

      assert {:ranked, _ordered, replay} = Capability.rank(context(), @declared, @opts)
      recorded = replay |> Jason.encode!() |> Jason.decode!()

      assert {:ranked, [@dear, @cheap], swept} =
               Capability.replay(recorded, context(), @declared, min_score_pct: 0.7)

      assert swept.feature_values.min_score_pct == 0.7
    end

    test "an empty record — a decision another strategy ranked — replays under the evaluator's opts" do
      scores(%{@cheap => 0.2, @dear => 0.95})

      # `Ixway.Observe.Routing.Eval` hands `%{}` when the recorded strategy was
      # not this one, which is every decision on a window ranked by `Stage`.
      # Injecting `complexity_level: nil` from the missing record made
      # `rank/3` refuse its own options, and the first live read of this
      # strategy over 1312 Stage decisions replayed none of them.
      assert {:ranked, [@dear, @cheap], replayed} =
               Capability.replay(%{}, context(), @declared, @opts)

      assert replayed.feature_values.complexity_level == :routine
    end

    test "a record whose class is no longer in the vocabulary declines" do
      scores(%{@cheap => 0.8, @dear => 0.95})

      recorded = %{"feature_values" => %{"task_class" => "telepathy"}}

      assert Capability.replay(recorded, context(), @declared, []) == :fallback
    end
  end

  test "the work classes agree with the context module's vocabulary" do
    # Restated in the strategy on purpose — a request-path module must not
    # reach a Postgres reader for a list of atoms — so this is what stops the
    # two drifting.
    assert Enum.map(Capability.work_classes(), &Atom.to_string/1) ==
             Ixway.Capabilities.work_classes()
  end

  ## Fixtures

  defp context do
    %{
      requested_model: "ixway/auto",
      intent: nil,
      constraints: %{},
      dialect: :anthropic,
      session_id: "s",
      request: %{},
      parsed_body: nil,
      candidate_states: [],
      # Never forced: this strategy gates on evidence, not on price.
      prices: fn -> %{} end
    }
  end

  # Replaces the whole table: one row per target at the default class and
  # level, which is what most cases need.
  defp scores(by_target, opts \\ []) do
    CapabilityScores.replace_all(
      Enum.map(by_target, fn {target, score} -> entry(target, score, opts) end)
    )
  end

  # Adds one row without disturbing the rest, for the cases that need two rows
  # at different levels or confidences.
  # Last, not first: `:ets.insert/2` over a list keeps the final entry for a
  # repeated key, so appending is what makes this an overwrite.
  defp put(target, score, opts \\ []) do
    CapabilityScores.replace_all(CapabilityScores.all() ++ [entry(target, score, opts)])
  end

  defp entry(target, score, opts) do
    {{target.model, Keyword.get(opts, :class, "code_repair"),
      Keyword.get(opts, :level, "routine")},
     %{
       score: score,
       confidence: Keyword.get(opts, :confidence, :medium),
       n_sources: Keyword.get(opts, :n_sources, 1),
       sample_n: Keyword.get(opts, :sample_n),
       stratified: Keyword.get(opts, :stratified, true),
       as_of: Keyword.get(opts, :as_of, DateTime.utc_now())
     }}
  end
end
