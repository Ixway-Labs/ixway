defmodule Ixway.Gateway.Routing.TaskIntentJudgedTest do
  @moduledoc """
  Task intent's judged and carried sources (ADR-0287): the `kind` question,
  the cache it is published to, and how a request reads a judged label for
  its own ask or the session's carried one. Judgments are planted through
  `State.payloads/1`, the same projection a committed row takes, so no
  judge is called here; the worker and blocking tests call a stub.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Intent, Registry, Router}
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Gateway.Routing.{SystemOne, SystemOne.Cache, TaskIntent}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Routing.Intelligence.{Config, Judgment, Policy, Questions, State}

  @claude %{backend: "anthropic", model: "claude-std"}
  @gpt %{backend: "openai", model: "gpt-big"}
  @qwen %{backend: "local", model: "qwen"}
  @pool [@claude, @gpt, @qwen]

  @tasks [
    %{name: "architecture", definition: "Designing systems.", targets: [@gpt]},
    %{name: "ui", definition: "Front-end work.", targets: [@qwen, @claude]},
    %{name: "subagent", targets: [@qwen]}
  ]

  @opts [tasks: @tasks, judge: "judge"]

  setup do
    old = :ets.lookup(SettingsCache.table(), Config.setting())
    Cache.reset()
    Cache.ready(Process.whereis(Cache))
    {:ok, profile} = Config.profile(%{"provider" => "typesafe"})
    {:ok, _} = Settings.put(Config.setting(), %{"judge" => profile})

    on_exit(fn ->
      Cache.reset()
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
    end)

    %{profile: profile}
  end

  defp intent(opts \\ @opts, name \\ "ixway/tasks"),
    do: %Intent{
      name: name,
      capability: :standard,
      mode: :enforce,
      pin: false,
      targets: @pool,
      strategy: {TaskIntent, opts}
    }

  defp body(text \\ "Lay out the settings page."),
    do: %{"messages" => [%{"role" => "user", "content" => text}]}

  defp context(overrides \\ %{}) do
    Map.merge(
      %{
        intent: intent(),
        key_role: nil,
        session_id: "session",
        virtual_key_id: "owner",
        parsed_body: body(),
        task_signals: TaskIntent.signals(nil, nil, nil)
      },
      overrides
    )
  end

  defp ask_hash(body) do
    {:ok, ask} = Ask.from_body(body)
    SystemOne.ask_hash(ask)
  end

  defp generation(intent \\ intent(), opts \\ @opts, agent \\ :main),
    do: TaskIntent.evidence_generation(TaskIntent.generation(intent, opts), agent)

  # A committed `kind` judgment, projected into this node's cache exactly
  # as `State` projects a published row.
  defp judge!(answers, opts) do
    body = Keyword.get(opts, :body, body())
    reason = Keyword.fetch!(opts, :reason)
    at = Keyword.get(opts, :at, DateTime.utc_now())

    row = %Judgment{
      id: Ecto.UUID.generate(),
      request_id: Ecto.UUID.generate(),
      virtual_key_id: Keyword.get(opts, :key, "owner"),
      session_id: Keyword.get(opts, :session, "session"),
      intent: Keyword.get(opts, :intent, "ixway/tasks"),
      generation: Keyword.get(opts, :generation, generation()),
      source: "live",
      purpose: "kind",
      verdict: "ready",
      reason: reason,
      answers: answers,
      ask_hash: ask_hash(body),
      question_revision: Questions.revision("kind"),
      profile_revision: "rev",
      source_requested_at: at,
      judged_at: Keyword.get(opts, :judged_at, at)
    }

    Enum.each(State.payloads(row), &assert(:ok == Cache.put(&1.key, &1.value)))
    row
  end

  defp kind(label, p, rest \\ %{}) do
    probabilities =
      Map.merge(
        %{"architecture" => 0.0, "ui" => 0.0, "unknown" => 0.0, "other" => 0.0},
        Map.put(rest, label, p)
      )

    %{"kind" => %{"type" => "choice", "choice" => label, "probabilities" => probabilities}}
  end

  defp rank(context \\ context(), opts \\ @opts), do: TaskIntent.rank(context, @pool, opts)

  describe "the kind question" do
    test "is one Choice over the profile's tasks, without subagent, plus unknown and other" do
      assert {:ok, prepared} =
               Questions.prepare("kind", TaskIntent.judgeable_tasks(@opts), %{})

      encoded = inspect(prepared, limit: :infinity, printable_limit: :infinity)
      assert encoded =~ "architecture"
      assert encoded =~ "Designing systems."
      assert encoded =~ "unknown"
      assert encoded =~ "other"
      refute encoded =~ "subagent"
      assert encoded =~ "untrusted evidence"
    end

    test "has its own revision, and leaves System One's unchanged" do
      assert Questions.revision("kind") == "system-one-kind@1"
      assert Questions.revision() == "system-one-questions@1"
      assert Questions.revision("task") == Questions.revision()
    end

    test "a profile with only the sub-agent lane has nothing to judge" do
      tasks = TaskIntent.judgeable_tasks(tasks: [%{name: "subagent", targets: [@qwen]}])
      assert {:error, :no_judgeable_tasks} = Questions.prepare("kind", tasks, %{})
    end

    test "is read by probability against the threshold, never by wire order" do
      names = ~w(architecture ui)
      assert {:label, "ui", 0.95} = Policy.kind(kind("ui", 0.95), names, 0.9)
      assert {:uncertain, "low_confidence", _} = Policy.kind(kind("ui", 0.6), names, 0.9)
      assert {:uncertain, "unknown_task", _} = Policy.kind(kind("unknown", 0.97), names, 0.9)
      assert {:other, _} = Policy.kind(kind("other", 0.97), names, 0.9)
      assert {:uncertain, "low_confidence", _} = Policy.kind(kind("other", 0.6), names, 0.9)
      tie = kind("ui", 0.5, %{"architecture" => 0.5})
      assert {:uncertain, "low_confidence", _} = Policy.kind(tie, names, 0.4)
      assert {:uncertain, "unknown_task", _} = Policy.kind(kind("gone", 0.99), names, 0.9)
      assert {:uncertain, "unknown_task", _} = Policy.kind(%{}, names, 0.9)
    end
  end

  describe "the cache" do
    test "merges a purpose it does not know newest-first instead of crashing its owner" do
      owner = Process.whereis(Cache)
      key = {"k", "s", "i", "g", "a"}
      assert :ok = Cache.put(key, %{"later_purpose" => %{"order" => [1, "a"], "v" => 1}})
      assert :ok = Cache.put(key, %{"later_purpose" => %{"order" => [2, "b"], "v" => 2}})
      assert :ok = Cache.put(key, %{"later_purpose" => %{"order" => [0, "c"], "v" => 0}})
      assert :ok = Cache.put(key, %{"kind" => %{"order" => [1, "a"]}})
      assert :ok = Cache.put(key, %{"kind" => %{"order" => [3, "a"]}})
      assert Process.whereis(Cache) == owner

      assert {:ok, %{"later_purpose" => %{"v" => 2}, "kind" => %{"order" => [3, "a"]}}} =
               Cache.lookup(key)
    end

    test "a carried label converges whatever order judgments arrive in" do
      decided = fn order, label ->
        %{
          "accepted" => %{"label" => label},
          "accepted_order" => order,
          "latest" => %{"label" => label},
          "order" => order
        }
      end

      # A confident `other` clears the label; an uncertain one is only seen.
      other = %{
        "accepted" => nil,
        "accepted_order" => [3, "c"],
        "latest" => %{"reason" => "outside_tasks"},
        "order" => [3, "c"]
      }

      uncertain = fn order ->
        %{
          "accepted" => nil,
          "accepted_order" => nil,
          "latest" => %{"reason" => "low_confidence"},
          "order" => order
        }
      end

      cases = [
        # The newest decisive judgment is a task: it is carried.
        {[decided.([1, "a"], "ui"), decided.([2, "b"], "architecture"), uncertain.([4, "d"])],
         %{"label" => "architecture"}, %{"reason" => "low_confidence"}},
        # The newest decisive judgment is `other`: nothing is carried.
        {[decided.([1, "a"], "ui"), other, uncertain.([4, "d"])], nil,
         %{"reason" => "low_confidence"}},
        # A task decided after `other` is carried again.
        {[other, decided.([5, "e"], "ui"), uncertain.([4, "d"])], %{"label" => "ui"},
         %{"label" => "ui"}},
        # Uncertain judgments alone carry nothing.
        {[uncertain.([1, "a"]), uncertain.([2, "b"])], nil, %{"reason" => "low_confidence"}}
      ]

      for {entries, accepted, latest} <- cases, permutation <- permutations(entries) do
        merged = Enum.reduce(permutation, &Cache.merge_carry(&2, &1))
        assert merged["accepted"] == accepted, inspect(permutation)
        assert merged["latest"] == latest, inspect(permutation)
      end
    end

    test "a sweep drops task evidence past the carry lifetime and frees its keys" do
      expired =
        DateTime.add(DateTime.utc_now(), -TaskIntent.carry_ttl_ms() - 60_000, :millisecond)

      old = judge!(kind("ui", 0.97), reason: nil, at: expired, session: "old")
      fresh = judge!(kind("ui", 0.97), reason: nil, session: "fresh")
      system_one = {"owner", "s1", "ixway/s1", "g", "a"}
      :ok = Cache.put(system_one, %{"task" => %{"order" => [1, "a"], "evaluated_at_ms" => 0}})

      [old_exact, old_carry] = Enum.map(State.payloads(old), & &1.key)
      [fresh_exact, fresh_carry] = Enum.map(State.payloads(fresh), & &1.key)

      :ok = Cache.sweep()

      assert Cache.lookup(old_exact) == :none
      assert Cache.lookup(old_carry) == :none
      assert {:ok, %{"kind" => _}} = Cache.lookup(fresh_exact)
      assert {:ok, %{"carry" => _}} = Cache.lookup(fresh_carry)
      # System One's own evidence has no such lifetime and is left alone.
      assert {:ok, %{"task" => _}} = Cache.lookup(system_one)
    end
  end

  describe "a full cache" do
    test "is recorded, does not block, and still asks for the deferred judgment" do
      # Fill the cache to its limit with other keys.
      for n <- 1..100_000, do: Cache.put({:filler, n}, %{"task" => %{"order" => [n, "f"]}})
      assert Cache.put({:filler, :one_more}, %{"task" => %{"order" => [0, "f"]}}) == :full
      assert Cache.full?()

      assert {:ranked, @pool, replay} = rank()
      assert replay.fallback == "judge_unavailable"
      assert replay.feature_values["judged"] == "cache_full"
      assert replay.feature_values["judge_wanted"] == true

      Cache.reset()
      Cache.ready(Process.whereis(Cache))
      refute Cache.full?()
    end
  end

  defp permutations([]), do: [[]]

  defp permutations(list),
    do: for(item <- list, rest <- permutations(list -- [item]), do: [item | rest])

  describe "a judged label for this ask" do
    test "moves the lane to the front and records evidence, never text" do
      row = judge!(kind("ui", 0.97), reason: nil)
      assert {:ranked, [@qwen, @claude, @gpt], replay} = rank()
      assert replay.fallback == nil
      assert replay.pin_scope == "ui"
      features = replay.feature_values
      assert features["source"] == "judge"
      assert features["label"] == "ui"
      assert features["probability"] == 0.97
      assert features["judgment_id"] == row.id
      assert features["ask_hash"] == row.ask_hash
      assert features["evidence_generation"] == generation()
      assert is_integer(features["evidence_age_ms"])
      assert features["judge_wanted"] == false
      refute Jason.encode!(replay) =~ "settings page"
    end

    test "a header and the agent signal still come first" do
      judge!(kind("ui", 0.97), reason: nil)
      header = context(%{task_signals: TaskIntent.signals("architecture", nil, nil)})
      assert {:ranked, [@gpt | _], %{feature_values: %{"source" => "header"}}} = rank(header)
    end

    test "low confidence, unknown and other each fall back with their reason" do
      for {answers, reason, expected} <- [
            {kind("ui", 0.6), "low_confidence", "low_confidence"},
            {kind("unknown", 0.97), "unknown_task", "unknown_task"},
            {kind("other", 0.97), "outside_tasks", "unknown_task"}
          ] do
        Cache.reset()
        Cache.ready(Process.whereis(Cache))
        judge!(answers, reason: reason)
        assert {:ranked, @pool, replay} = rank()
        assert replay.fallback == expected
        assert replay.feature_values["judge_wanted"] == false
      end
    end

    test "evidence older than the carry lifetime is stale, and asks to be judged again" do
      old = DateTime.add(DateTime.utc_now(), -(TaskIntent.carry_ttl_ms() + 60_000), :millisecond)
      judge!(kind("ui", 0.97), reason: nil, at: old)
      assert {:ranked, @pool, replay} = rank()
      assert replay.fallback == "stale"
      assert replay.feature_values["judge_wanted"] == true
    end

    test "a threshold above the recorded probability refuses it at read and on replay" do
      judge!(kind("ui", 0.92), reason: nil)
      strict = Keyword.put(@opts, :threshold, 0.95)
      # A changed threshold is a new generation: the old label is not read.
      assert {:ranked, @pool, %{fallback: "no_label"}} = rank(context(), strict)

      {:ranked, _ranked, replay} = rank()
      recorded = replay |> Jason.encode!() |> Jason.decode!()

      assert {:ranked, @pool, %{fallback: "low_confidence"}} =
               TaskIntent.replay(recorded, %{}, @pool, strict)

      assert {:ranked, [@qwen | _], %{fallback: nil}} =
               TaskIntent.replay(recorded, %{}, @pool, @opts)
    end

    test "with no evidence the request falls back and asks for a judgment" do
      assert {:ranked, @pool, replay} = rank()
      assert replay.fallback == "no_label"
      assert replay.feature_values["judged"] == "none"
      assert replay.feature_values["judge_wanted"] == true
    end
  end

  describe "when the judge cannot be consulted" do
    test "a missing, disabled or non-local judge is unavailable", %{profile: profile} do
      assert {:ranked, @pool, %{fallback: "judge_unavailable"}} =
               rank(context(), Keyword.put(@opts, :judge, "absent"))

      {:ok, _} = Settings.put(Config.setting(), %{"judge" => %{profile | "enabled" => false}})
      assert {:ranked, @pool, %{fallback: "judge_unavailable"}} = rank()

      {:ok, _} = Settings.put(Config.setting(), %{"judge" => profile})
      local_only = context(%{intent: %{intent() | residency: :local_only}})
      assert {:ranked, @pool, replay} = rank(local_only)
      assert replay.fallback == "judge_unavailable"
      assert replay.feature_values["judge_wanted"] == false
    end

    test "a private key is never offered to a judge, even with evidence cached" do
      judge!(kind("ui", 0.97), reason: nil)
      private = %{privacy_mode: true, project_private: false}

      signals = TaskIntent.signals(nil, nil, nil, key: private, request_id: "r")
      assert signals.private
      assert {:ranked, @pool, replay} = rank(context(%{task_signals: signals}))
      assert replay.fallback == "private"
      assert replay.feature_values["judge_wanted"] == false
      assert replay.feature_values["ask_hash"] == nil
    end

    test "an ask the judge cannot read is ask_unavailable" do
      image = %{
        "messages" => [
          %{"role" => "user", "content" => [%{"type" => "image", "source" => %{}}]}
        ]
      }

      assert {:ranked, @pool, %{fallback: "ask_unavailable"}} =
               rank(context(%{parsed_body: image}))
    end

    test "discovery off, no judge and no client-named session consult nothing" do
      judge!(kind("ui", 0.97), reason: nil)

      assert {:ranked, @pool, %{fallback: "discovery_off"}} =
               rank(context(), Keyword.put(@opts, :discovery, "off"))

      assert {:ranked, @pool, %{fallback: "no_label"}} =
               rank(context(), Keyword.delete(@opts, :judge))

      assert {:ranked, @pool, replay} = rank(context(%{session_id: nil}))
      assert replay.fallback == "no_label"
      assert replay.feature_values["judge"] == "no_session"

      only_subagent = [tasks: [%{name: "subagent", targets: [@qwen]}], judge: "judge"]
      assert {:ranked, @pool, replay} = rank(context(), only_subagent)
      assert replay.feature_values["judge"] == "nothing_to_judge"
      assert replay.feature_values["judge_wanted"] == false
    end

    test "ixway's own traffic reads nothing" do
      judge!(kind("ui", 0.97), reason: nil)
      assert {:ranked, @pool, replay} = rank(context(%{key_role: "routing"}))
      assert replay.fallback == "internal_request"
      assert replay.feature_values["ask_hash"] == nil
    end
  end

  describe "a carried label" do
    test "is reused for a new ask in the session" do
      first = judge!(kind("ui", 0.97), reason: nil)

      assert {:ranked, [@qwen | _], replay} =
               rank(context(%{parsed_body: body("Now the footer.")}))

      assert replay.feature_values["source"] == "carried"
      assert replay.feature_values["judgment_id"] == first.id
      assert replay.feature_values["judged"] == "none"
      # The new ask has no judgment of its own yet: it asks for one.
      assert replay.feature_values["judge_wanted"] == true
    end

    test "a confident different task replaces it; an uncertain one leaves it, recorded" do
      at = DateTime.utc_now()
      judge!(kind("ui", 0.97), reason: nil, at: DateTime.add(at, -3))

      judge!(kind("architecture", 0.95),
        reason: nil,
        body: body("Plan the storage layer."),
        at: DateTime.add(at, -2)
      )

      later = context(%{parsed_body: body("Next step?")})
      assert {:ranked, [@gpt | _], %{feature_values: %{"label" => "architecture"}}} = rank(later)

      uncertain =
        judge!(kind("ui", 0.6),
          reason: "low_confidence",
          body: body("Hmm."),
          at: DateTime.add(at, -1)
        )

      assert {:ranked, [@gpt | _], replay} = rank(later)
      assert replay.feature_values["carried"] == "carried_over_uncertain"
      refute replay.feature_values["judgment_id"] == uncertain.id

      # The uncertain ask itself is not carried over: its own judgment says
      # it is uncertain, and the session's label still applies to it.
      assert {:ranked, [@gpt | _], replay} = rank(context(%{parsed_body: body("Hmm.")}))
      assert replay.feature_values["judged"] == "low_confidence"
      assert replay.feature_values["source"] == "carried"
    end

    test "a confident other clears it" do
      judge!(kind("ui", 0.97), reason: nil, at: DateTime.add(DateTime.utc_now(), -2))
      judge!(kind("other", 0.97), reason: "outside_tasks", body: body("Write a haiku."))

      assert {:ranked, @pool, %{fallback: "no_label"}} =
               rank(context(%{parsed_body: body("And?")}))

      assert {:ranked, @pool, %{fallback: "unknown_task"}} =
               rank(context(%{parsed_body: body("Write a haiku.")}))
    end

    test "is not kept past its lifetime by uncertain judgments" do
      old = DateTime.add(DateTime.utc_now(), -(TaskIntent.carry_ttl_ms() + 60_000), :millisecond)
      judge!(kind("ui", 0.97), reason: nil, at: old)
      judge!(kind("ui", 0.6), reason: "low_confidence", body: body("Still?"))

      assert {:ranked, @pool, replay} = rank(context(%{parsed_body: body("Anything?")}))
      assert replay.fallback == "stale"
    end

    test "is scoped to key, session, intent and taxonomy" do
      judge!(kind("ui", 0.97), reason: nil)
      next = body("Next.")

      for context <- [
            context(%{parsed_body: next, virtual_key_id: "another-key"}),
            context(%{parsed_body: next, session_id: "another-session"}),
            context(%{parsed_body: next, intent: intent(@opts, "ixway/other")})
          ] do
        assert {:ranked, @pool, %{fallback: "no_label"}} = rank(context)
      end

      [first | rest] = @tasks
      edited = Keyword.put(@opts, :tasks, [Map.put(first, :definition, "Changed.") | rest])

      assert {:ranked, @pool, %{fallback: "no_label"}} =
               rank(context(%{parsed_body: next}), edited)

      assert {:ranked, [@qwen | _], %{feature_values: %{"source" => "carried"}}} =
               rank(context(%{parsed_body: next}))
    end

    test "a sub-agent's judgment is never the main thread's, nor the reverse" do
      opts = without_subagent()
      sub = TaskIntent.signals(nil, "agent-7", nil, agent_header: :claude_code)

      judge!(kind("architecture", 0.97),
        reason: nil,
        generation: generation(intent(opts), opts, :subagent)
      )

      main = context(%{parsed_body: body("Next.")})
      assert {:ranked, @pool, %{fallback: "no_label"}} = TaskIntent.rank(main, @pool, opts)

      sub_context = context(%{parsed_body: body("Next."), task_signals: sub})
      assert {:ranked, [@gpt | _], replay} = TaskIntent.rank(sub_context, @pool, opts)
      assert replay.feature_values["source"] == "carried"

      assert replay.feature_values["evidence_generation"] ==
               generation(intent(opts), opts, :subagent)
    end
  end

  test "shadow records the judged lane and dispatches declared order" do
    snapshot = Registry.snapshot()
    old_config = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Registry.restore(snapshot)
      Application.put_env(:ixway, Ixway.Gateway, old_config)
    end)

    pairs = [{"anthropic", "claude-std"}, {"openai", "gpt-big"}, {"local", "qwen"}]

    backends =
      for {id, model} <- pairs do
        %{
          id: id,
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: [model]
        }
      end

    capabilities =
      for {id, model} <- pairs,
          do: %{backend: id, model: model, class: :standard, capabilities: [:completion]}

    shadow = %{intent() | mode: :shadow} |> Map.from_struct()

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      intents: [shadow],
      declared_capabilities: capabilities
    )

    :ok = Registry.reload()
    judge!(kind("ui", 0.97), reason: nil)

    assert {:ok, decision} =
             Router.route("ixway/tasks",
               session_id: "session",
               virtual_key_id: "owner",
               parsed_body: body(),
               task_signals: TaskIntent.signals(nil, nil, nil)
             )

    assert decision.strategy.mode == :shadow
    assert decision.strategy.replay.feature_values["source"] == "judge"
    assert hd(decision.strategy.ranked) == @qwen
    assert decision.selected == @claude
  end

  defp without_subagent,
    do: Keyword.put(@opts, :tasks, Enum.reject(@tasks, &(&1.name == "subagent")))
end
