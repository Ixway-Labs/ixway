defmodule Ixway.Gateway.Routing.TaskIntentTest do
  @moduledoc """
  The strategy on its own: option validation, the bounded request signals,
  ranking as a strict permutation with a closed fallback vocabulary, and
  replay over its own record. Pure — no registry, no ETS, no settings — so
  it runs async; the router and plug tests cover the request path.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.TaskIntent

  @claude %{backend: "anthropic", model: "claude-std"}
  @gpt %{backend: "openai", model: "gpt-big"}
  @qwen %{backend: "local", model: "qwen"}
  @pool [@claude, @gpt, @qwen]

  @tasks [
    %{
      name: "architecture",
      definition: "Designing systems and planning large changes.",
      targets: [@gpt]
    },
    %{name: "ui", definition: "Front-end and styling work.", targets: [@qwen, @claude]},
    %{name: "subagent", targets: [@qwen]}
  ]

  @opts [tasks: @tasks]

  defp context(signals, overrides \\ %{}) do
    Map.merge(
      %{
        intent: %{name: "ixway/tasks"},
        key_role: nil,
        session_id: "session",
        task_signals: signals
      },
      overrides
    )
  end

  defp header(label), do: TaskIntent.signals(label, nil, nil)

  describe "validate_opts/1" do
    test "accepts a task list with optional judge, discovery and threshold" do
      assert :ok = TaskIntent.validate_opts(@opts)

      assert :ok =
               TaskIntent.validate_opts(
                 tasks: @tasks,
                 judge: "judge",
                 discovery: "blocking",
                 threshold: 1.0
               )

      assert :ok = TaskIntent.validate_opts(tasks: @tasks, discovery: :off, threshold: 0.51)
    end

    test "refuses what cannot configure a ranking" do
      for {opts, message} <- [
            {[], "tasks must list"},
            {[tasks: []], "tasks must list"},
            {[tasks: "ui"], "tasks must list"},
            {[tasks: @tasks, extra: 1], "unknown option"},
            {[tasks: @tasks, judge: ""], "judge"},
            {[tasks: @tasks, judge: String.duplicate("j", 129)], "judge"},
            {[tasks: @tasks, discovery: "sometimes"], "discovery"},
            {[tasks: @tasks, threshold: 0.5], "threshold"},
            {[tasks: @tasks, threshold: 1.01], "threshold"},
            {[tasks: @tasks, threshold: "0.9"], "threshold"},
            {[tasks: [%{name: "ui", targets: [@qwen]}, %{name: "ui", targets: [@gpt]}]],
             "unique"},
            {[tasks: [%{name: "unknown", targets: [@qwen]}]], "reserved"},
            {[tasks: [%{name: "other", targets: [@qwen]}]], "reserved"},
            {[tasks: [%{name: "UI", targets: [@qwen]}]], "lowercase"},
            {[tasks: [%{name: "9lives", targets: [@qwen]}]], "lowercase"},
            {[tasks: [%{name: String.duplicate("a", 33), targets: [@qwen]}]], "lowercase"},
            {[tasks: [%{name: "ui", targets: []}]], "at least one target"},
            {[tasks: [%{name: "ui", targets: [@qwen, @qwen]}]], "twice"},
            {[tasks: [%{name: "ui", targets: [%{backend: "local"}]}]], "backend and a model"},
            {[tasks: [%{name: "ui", targets: [Map.put(@qwen, :weight, 1)]}]],
             "backend and a model"},
            {[tasks: [%{name: "ui", targets: [@qwen], colour: "red"}]], "unknown task field"},
            {[tasks: [%{name: "ui", targets: [@qwen], definition: "two\nlines"}]], "one line"},
            {[tasks: [%{name: "ui", targets: [@qwen], definition: String.duplicate("d", 241)}]],
             "too long"},
            # 240 graphemes, but each one built of a letter and many combining
            # marks: within the grapheme bound, far past the byte bound.
            {[
               tasks: [
                 %{
                   name: "ui",
                   targets: [@qwen],
                   definition: String.duplicate("e" <> String.duplicate("\u0301", 8), 240)
                 }
               ]
             ], "too long"},
            {[tasks: [%{name: "ui", targets: [@qwen], definition: " "}]], "empty"},
            {[tasks: [%{name: "ui", targets: [@qwen]}], judge: "judge"], "needs a definition"}
          ] do
        assert {:error, error} = TaskIntent.validate_opts(opts), inspect(opts)
        assert error =~ message, "#{inspect(opts)}: #{error}"
      end

      assert {:error, _} = TaskIntent.validate_opts(:not_a_list)
      assert {:error, _} = TaskIntent.validate_opts([{"tasks", @tasks}])

      too_many = for n <- 1..17, do: %{name: "task#{n}", targets: [@qwen]}
      assert {:error, _} = TaskIntent.validate_opts(tasks: too_many)

      wide = for n <- 1..33, do: %{backend: "b#{n}", model: "m"}
      assert {:error, _} = TaskIntent.validate_opts(tasks: [%{name: "ui", targets: wide}])
    end

    test "subagent needs no definition even when a judge is named" do
      assert :ok =
               TaskIntent.validate_opts(
                 tasks: [%{name: "subagent", targets: [@qwen]}],
                 judge: "judge"
               )
    end
  end

  describe "the intent's own targets" do
    test "a task may name only the profile's primary models" do
      assert :ok = TaskIntent.validate_targets(@pool, @opts)

      assert {:error, message} = TaskIntent.validate_targets([@claude, @qwen], @opts)
      assert message =~ "architecture: openai/gpt-big"
    end

    test "is refused at intent load, including a reserve fallback" do
      base = %{name: "ixway/tasks", capability: :standard, targets: @pool}

      assert %Intent{} = Intent.from_config!(Map.put(base, :strategy, {TaskIntent, @opts}))

      assert_raise ArgumentError, ~r/the profile's own models/, fn ->
        Intent.from_config!(
          %{
            base
            | targets: [@claude, @qwen]
          }
          |> Map.put(:strategy, {TaskIntent, @opts})
        )
      end

      # A reserve never reaches a strategy, so a lane naming one could never
      # take it.
      assert_raise ArgumentError, ~r/architecture: openai\/gpt-big/, fn ->
        base
        |> Map.put(:fallbacks, %{capacity: @gpt})
        |> Map.put(:strategy, {TaskIntent, @opts})
        |> Intent.from_config!()
      end
    end
  end

  describe "signals/3" do
    test "the header is a bounded label, never the raw value" do
      assert %{explicit: nil, agent: :main} = TaskIntent.signals(nil, nil, nil)
      assert %{explicit: {:label, "ui"}} = TaskIntent.signals("ui", nil, nil)
      assert %{explicit: {:label, "ui"}} = TaskIntent.signals("  UI ", nil, nil)
      assert %{explicit: :malformed} = TaskIntent.signals("ui; drop table", nil, nil)
      assert %{explicit: :malformed} = TaskIntent.signals("", nil, nil)
      assert %{explicit: :malformed} = TaskIntent.signals(String.duplicate("a", 65), nil, nil)
    end

    test "a parent id is a sub-agent under either convention" do
      assert %{agent: :subagent} = TaskIntent.signals(nil, nil, "parent-1")
      assert %{agent: :subagent} = TaskIntent.signals(nil, "agent-1", "parent-1")

      assert %{agent: :subagent} =
               TaskIntent.signals(nil, nil, "parent-1", agent_header: :claude_code)
    end

    test "an agent id alone is a sub-agent only in Claude Code's shape" do
      assert %{agent: :subagent} =
               TaskIntent.signals(nil, "agent-1", nil, agent_header: :claude_code)

      assert %{agent: :main} = TaskIntent.signals(nil, "agent-1", nil)
      assert %{agent: :main} = TaskIntent.signals(nil, "agent-1", nil, agent_header: :ixway)
      assert %{agent: :main} = TaskIntent.signals(nil, "agent-1", "", agent_header: :ixway)
    end

    test "no id is the main agent" do
      assert %{agent: :main} = TaskIntent.signals(nil, "", "")
      assert %{agent: :main} = TaskIntent.signals(nil, nil, nil, agent_header: :claude_code)
    end
  end

  describe "rank/3" do
    test "a stated task moves its surviving lane to the front, in the lane's order" do
      assert {:ranked, ranked, replay} = TaskIntent.rank(context(header("ui")), @pool, @opts)

      assert ranked == [@qwen, @claude, @gpt]
      assert replay.fallback == nil
      assert replay.pin_scope == "ui"
      assert replay.verdict == "task_lane"
      assert replay.feature_values["label"] == "ui"
      assert replay.feature_values["source"] == "header"
      assert replay.feature_values["lane_available"] == 2
      assert is_binary(replay.feature_values["generation"])
      assert {:ok, _} = Jason.encode(replay)
    end

    test "is a permutation of whatever the filters left, never adding a lane target" do
      # The router filtered out the lane's qwen; it must not come back.
      candidates = [@gpt, @claude]
      assert {:ranked, ranked, replay} = TaskIntent.rank(context(header("ui")), candidates, @opts)
      assert ranked == [@claude, @gpt]
      assert replay.feature_values["lane_available"] == 1
      assert Enum.sort(ranked) == Enum.sort(candidates)
    end

    test "a lane with no survivor falls back to declared order" do
      assert {:ranked, [@claude, @qwen], replay} =
               TaskIntent.rank(context(header("architecture")), [@claude, @qwen], @opts)

      assert replay.fallback == "targets_unavailable"
      assert replay.pin_scope == nil
      assert replay.feature_values["label"] == "architecture"
    end

    test "the header outranks the agent signal; the agent signal takes subagent" do
      both = TaskIntent.signals("architecture", "agent-1", nil, agent_header: :claude_code)

      assert {:ranked, [@gpt | _], %{pin_scope: "architecture"}} =
               TaskIntent.rank(context(both), @pool, @opts)

      agent = TaskIntent.signals(nil, "agent-1", nil, agent_header: :claude_code)

      assert {:ranked, [@qwen, @claude, @gpt], replay} =
               TaskIntent.rank(context(agent), @pool, @opts)

      assert replay.feature_values["source"] == "agent"
      assert replay.feature_values["agent"] == "subagent"
      assert replay.pin_scope == "subagent"
    end

    test "an unknown or malformed header is ignored, recorded, and never echoed" do
      for value <- ["billing", "Bad Value!"] do
        assert {:ranked, @pool, replay} = TaskIntent.rank(context(header(value)), @pool, @opts)
        assert replay.fallback == "unknown_explicit_task"
        refute Jason.encode!(replay) =~ "billing"
        refute Jason.encode!(replay) =~ "Bad Value"
      end

      # Ignored, so a later source still decides.
      signals = TaskIntent.signals("billing", "agent-1", nil, agent_header: :claude_code)

      assert {:ranked, [@qwen | _], replay} = TaskIntent.rank(context(signals), @pool, @opts)
      assert replay.fallback == nil
      assert replay.feature_values["explicit"] == "unknown_explicit_task"
    end

    test "no label, discovery off, a main agent without subagent, and no signals at all" do
      assert {:ranked, @pool, %{fallback: "no_label"}} =
               TaskIntent.rank(context(header(nil)), @pool, @opts)

      assert {:ranked, @pool, %{fallback: "discovery_off"}} =
               TaskIntent.rank(context(header(nil)), @pool, Keyword.put(@opts, :discovery, "off"))

      no_subagent = [tasks: Enum.reject(@tasks, &(&1.name == "subagent"))]

      assert {:ranked, @pool, %{fallback: "no_label"}} =
               TaskIntent.rank(
                 context(TaskIntent.signals(nil, "a", nil, agent_header: :claude_code)),
                 @pool,
                 no_subagent
               )

      assert {:ranked, @pool, %{fallback: "no_label"}} =
               TaskIntent.rank(Map.delete(context(nil), :task_signals), @pool, @opts)
    end

    test "an ixway-internal request is never ranked" do
      ctx = context(header("ui"), %{key_role: "routing"})
      assert {:ranked, @pool, replay} = TaskIntent.rank(ctx, @pool, @opts)
      assert replay.fallback == "internal_request"
      assert replay.pin_scope == nil
    end

    test "every fallback it records is in the closed vocabulary" do
      for signals <- [header(nil), header("billing"), header("architecture")],
          {:ranked, _, %{fallback: reason}} <-
            [TaskIntent.rank(context(signals), [@claude, @qwen], @opts)],
          reason != nil do
        assert reason in TaskIntent.fallback_reasons()
      end
    end
  end

  describe "generation/2" do
    test "changes with the taxonomy, its targets, the judge and the threshold" do
      intent = %{name: "ixway/tasks"}
      base = TaskIntent.generation(intent, @opts)

      assert base == TaskIntent.generation(intent, @opts)
      refute base == TaskIntent.generation(%{name: "ixway/other"}, @opts)
      refute base == TaskIntent.generation(intent, Keyword.put(@opts, :judge, "judge"))
      refute base == TaskIntent.generation(intent, Keyword.put(@opts, :threshold, 0.8))

      edited = List.update_at(@tasks, 1, &%{&1 | definition: "Only CSS."})
      refute base == TaskIntent.generation(intent, tasks: edited)

      reordered = List.update_at(@tasks, 1, &%{&1 | targets: Enum.reverse(&1.targets)})
      refute base == TaskIntent.generation(intent, tasks: reordered)
    end
  end

  describe "replay/4" do
    test "reproduces its own verdicts from the JSON record" do
      for signals <- [
            header("ui"),
            header(nil),
            header("billing"),
            TaskIntent.signals(nil, "a", nil, agent_header: :claude_code)
          ] do
        {:ranked, ranked, replay} = TaskIntent.rank(context(signals), @pool, @opts)
        recorded = replay |> Jason.encode!() |> Jason.decode!()

        assert {:ranked, ^ranked, replayed} =
                 TaskIntent.replay(recorded, context(nil), @pool, @opts)

        assert replayed.fallback == replay.fallback
        assert replayed.pin_scope == replay.pin_scope
      end
    end

    test "tries a different lane over the same recorded label" do
      {:ranked, _, replay} = TaskIntent.rank(context(header("ui")), @pool, @opts)
      recorded = replay |> Jason.encode!() |> Jason.decode!()
      other = [tasks: [%{name: "ui", targets: [@gpt]}]]

      assert {:ranked, [@gpt, @claude, @qwen], _} =
               TaskIntent.replay(recorded, context(nil), @pool, other)

      assert {:ranked, @pool, %{fallback: "unknown_explicit_task"}} =
               TaskIntent.replay(recorded, context(nil), @pool, tasks: [hd(@tasks)])
    end

    test "declines another strategy's record" do
      assert :fallback = TaskIntent.replay(%{"strategy" => "stage"}, context(nil), @pool, @opts)
    end
  end
end
