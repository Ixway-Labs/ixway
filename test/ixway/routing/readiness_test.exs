defmodule Ixway.Routing.ReadinessTest do
  @moduledoc """
  Each strategy card's readiness, for "can decide" and for each reason it
  cannot (ADR-0249 decision 3). The check reads ETS and settings only, and
  works on a draft profile that nobody has saved.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Capability, CapabilityScores, Registry, RollingLatency}

  alias Ixway.Gateway.Routing.{
    CacheShadow,
    Classifier,
    Declared,
    Economic,
    Escalation,
    External,
    Live,
    Pool,
    Stage,
    SystemOne,
    TaskIntent
  }

  alias Ixway.Gateway.Routing.Capability, as: CapabilityStrategy
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Routing.Intelligence.Config, as: JudgeConfig
  alias Ixway.Routing.Readiness

  @fast %{"backend" => "cloud", "model" => "fast-model"}
  @smart %{"backend" => "cloud", "model" => "smart-model"}

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    external = Application.get_env(:ixway, External)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "cloud",
          provider: :anthropic,
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          models: ["fast-model", "smart-model"]
        }
      ],
      aliases: [],
      baseline: nil,
      # Stored bodies, so the notes below are the pin's alone; the
      # capture-off note has its own describe.
      raw_capture: true
    )

    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()
    Capability.put("cloud", "fast-model", [], :declared, :standard)
    Capability.put("cloud", "smart-model", [], :declared, :frontier)
    RollingLatency.publish(%{})
    CapabilityScores.reset()
    External.Cache.reset()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)

      if external,
        do: Application.put_env(:ixway, External, external),
        else: Application.delete_env(:ixway, External)

      :ets.delete(SettingsCache.table(), "gateway.topology")
      Registry.reload()
      RollingLatency.publish(%{})
      CapabilityScores.reset()
      External.Cache.reset()
      System.delete_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH")
    end)

    :ok
  end

  defp profile(overrides \\ %{}) do
    Map.merge(
      %{
        "name" => "ixway/ready",
        "capability" => "standard",
        "targets" => [@fast, @smart],
        "mode" => "enforce",
        "pin" => false,
        "residency" => "any"
      },
      overrides
    )
  end

  defp codes(result), do: Enum.map(result.reasons, & &1.code)

  defp measured(model) do
    now = System.system_time(:second)

    {{"cloud", model, true},
     %{
       samples: 6,
       excluded: 0,
       last_sample_at: now - 10,
       observed_at: now - 5,
       ttft_ms: 300.0,
       duration_ms: 900.0,
       output_tps: 40.0,
       window_seconds: 900
     }}
  end

  test "Declared always decides" do
    assert %{status: :ready, reasons: []} = Readiness.check(Declared, %{}, profile())
  end

  describe "Live" do
    test "a cold-start latency objective cannot decide yet, before anything is saved" do
      result = Readiness.check(Live, %{"objective" => "latency"}, profile())

      assert result.status == :cannot_decide
      assert codes(result) == [:no_latency_samples]
      assert hd(result.reasons).text =~ "2 of 2 models have no recent latency samples"
    end

    test "decides once every model has recent samples on this node" do
      RollingLatency.publish(Map.new([measured("fast-model"), measured("smart-model")]))
      assert %{status: :ready} = Readiness.check(Live, %{"objective" => "latency"}, profile())

      RollingLatency.publish(Map.new([measured("fast-model")]))
      result = Readiness.check(Live, %{"objective" => "latency"}, profile())
      assert hd(result.reasons).text =~ "1 of 2 models has no recent latency samples"
    end

    test "the cost objective also needs a price for every model" do
      RollingLatency.publish(Map.new([measured("fast-model"), measured("smart-model")]))
      result = Readiness.check(Live, %{"objective" => "cost"}, profile())

      assert result.status == :cannot_decide
      assert codes(result) == [:unpriced]
      assert hd(result.reasons).fix == :pricing
    end
  end

  describe "Stage" do
    test "decides when both classes have a model" do
      assert %{status: :ready} = Readiness.check(Stage, Readiness.defaults(Stage), profile())
    end

    test "decides with limits when a class is empty" do
      result =
        Readiness.check(Stage, Readiness.defaults(Stage), profile(%{"targets" => [@fast]}))

      assert result.status == :limited
      assert codes(result) == [:no_capable_model]
      assert hd(result.reasons).text =~ "so the other class leads"
    end
  end

  test "Pool by remaining quota with no subscription model ranks declared order" do
    assert %{status: :ready} = Readiness.check(Pool, %{"objective" => "round_robin"}, profile())

    result = Readiness.check(Pool, %{"objective" => "remaining_quota"}, profile())
    assert result.status == :limited
    assert codes(result) == [:no_quota]
  end

  test "Economic needs declared performance, prices and a compiled plan" do
    result = Readiness.check(Economic, %{}, profile())

    assert result.status == :cannot_decide
    assert codes(result) == [:no_declared_performance, :unpriced, :plan_not_compiled]
    assert hd(result.reasons).fix == :model_specs
  end

  test "Economic needs a cost for a local model, exactly as the plan compiler does" do
    config = Application.get_env(:ixway, Ixway.Gateway)

    local = %{
      id: "box",
      provider: :openai,
      dialect: :openai_chat,
      engine: :local,
      base_url: "http://127.0.0.1:2",
      models: ["local-model"]
    }

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.update!(config, :backends, &(&1 ++ [local]))
    )

    Registry.reload()
    Capability.put("box", "local-model", [], :declared, :standard)
    on_exit(fn -> SettingsCache.delete("routing.profiles") end)

    declared = %{"ttft_ms" => 100, "output_tps" => 50, "source_ref" => "declared/test"}
    profile = profile(%{"targets" => [%{"backend" => "box", "model" => "local-model"}]})

    {:ok, _} = Settings.put("routing.profiles", %{"box/local-model" => declared})
    result = Readiness.check(Economic, %{}, profile)

    assert [reason] = Enum.filter(result.reasons, &(&1.code == :local_uncosted))
    assert reason.text =~ "1 local model has no cost"
    assert reason.fix == :model_specs
    refute :unpriced in codes(result)

    {:ok, _} =
      Settings.put("routing.profiles", %{
        "box/local-model" => Map.put(declared, "marginal_usd_per_second", 0.001)
      })

    assert codes(Readiness.check(Economic, %{}, profile)) == [:plan_not_compiled]
  end

  describe "Capability" do
    test "needs a kind of work before readiness can be read" do
      result = Readiness.check(CapabilityStrategy, %{}, profile())
      assert result.status == :needs_options
      assert codes(result) == [:options_missing]
    end

    test "stands aside while any model is unscored, and decides once all are" do
      opts = %{"task_class" => "code_edit", "complexity_level" => "routine"}
      result = Readiness.check(CapabilityStrategy, opts, profile())
      assert result.status == :cannot_decide
      assert codes(result) == [:unscored]

      score = %{
        score: 0.7,
        confidence: :high,
        stratified: true,
        as_of: nil,
        samples: 10,
        source: "test"
      }

      CapabilityScores.replace_all([
        {{"fast-model", "code_edit", "routine"}, score},
        {{"smart-model", "code_edit", "routine"}, score}
      ])

      assert %{status: :ready} = Readiness.check(CapabilityStrategy, opts, profile())
    end
  end

  test "Cache shadow records in Shadow and cannot be Enforced" do
    assert %{status: :ready} = Readiness.check(CacheShadow, %{}, profile(%{"mode" => "shadow"}))

    result = Readiness.check(CacheShadow, %{}, profile())
    assert result.status == :cannot_decide
    assert codes(result) == [:shadow_only]
  end

  describe "External" do
    test "needs a configured router" do
      Application.delete_env(:ixway, External)
      result = Readiness.check(External, %{"route_id" => "auto"}, profile())

      assert result.status == :cannot_decide
      assert :router_not_configured in codes(result)
    end

    test "does not rank by class, so an empty class is no reason" do
      Application.put_env(:ixway, External, base_url: "http://router.test")
      opts = %{"route_id" => "auto", "call" => "inline"}

      assert %{status: :ready, reasons: []} =
               Readiness.check(External, opts, profile(%{"targets" => [@fast]}))
    end

    test "with the pin on, advisory never moves a session; inline decides its first request" do
      Application.put_env(:ixway, External, base_url: "http://router.test")
      pinned = profile(%{"pin" => true})

      assert [%{code: :pinned_first_request_falls_back}] =
               Readiness.check(External, %{"route_id" => "auto"}, pinned).notes

      assert [%{code: :pinned}] =
               Readiness.check(External, %{"route_id" => "auto", "call" => "inline"}, pinned).notes
    end

    test "advisory decides from cached verdicts, so a cold cache is a limit" do
      Application.put_env(:ixway, External, base_url: "http://router.test")
      opts = %{"route_id" => "auto", "call" => "advisory"}

      result = Readiness.check(External, opts, profile())
      assert result.status == :limited
      assert codes(result) == [:advisory_cold]

      External.Cache.put(
        "session-1",
        "ixway/ready",
        %{backend: "cloud", model: "smart-model"},
        :advisory
      )

      assert %{status: :ready} = Readiness.check(External, opts, profile())

      assert %{status: :ready} =
               Readiness.check(External, %{opts | "call" => "inline"}, profile())
    end
  end

  describe "Classifier" do
    setup do
      prompt = Classifier.Document.shipped(:prompt)
      card = Classifier.Document.shipped(:card)
      %{opts: %{"model" => "smart-model", "prompt_file" => prompt, "card_file" => card}}
    end

    test "deferred decides from the second request", %{opts: opts} do
      result = Readiness.check(Classifier, Map.put(opts, "call", "deferred"), profile())
      assert result.status == :limited
      assert codes(result) == [:first_request]
    end

    test "off declines", %{opts: opts} do
      result = Readiness.check(Classifier, Map.put(opts, "call", "off"), profile())
      assert result.status == :cannot_decide
      assert codes(result) == [:call_off]
    end

    test "blocking is ready by default and names the setting when disabled", %{opts: opts} do
      opts = Map.put(opts, "call", "blocking")

      assert {:ok, %{value: true, source: :default}} =
               Settings.resolve(Classifier.on_path_setting())

      assert %{status: :ready, reasons: []} = Readiness.check(Classifier, opts, profile())

      System.put_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH", "false")

      assert %{status: :cannot_decide, reasons: [reason]} =
               Readiness.check(Classifier, opts, profile())

      assert reason.code == :blocking_without_consent
      assert reason.fix == :routing_policy
      assert reason.text =~ "Allow blocking classification is off"
    end

    test "an empty class reads as a fallback, not as the other class leading", %{opts: opts} do
      opts = Map.put(opts, "call", "deferred")
      result = Readiness.check(Classifier, opts, profile(%{"targets" => [@fast]}))

      assert result.status == :limited
      assert [reason] = Enum.filter(result.reasons, &(&1.code == :no_capable_model))
      assert reason.text =~ "falls back to declared order"
      refute reason.text =~ "other class leads"
    end

    test "with the pin on, a deferred profile never moves a session", %{opts: opts} do
      pinned = profile(%{"pin" => true})

      assert [%{code: :pinned_first_request_falls_back, text: text}] =
               Readiness.check(Classifier, Map.put(opts, "call", "deferred"), pinned).notes

      assert text =~ "never moves a session"

      System.put_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH", "true")

      assert [%{code: :pinned}] =
               Readiness.check(Classifier, Map.put(opts, "call", "blocking"), pinned).notes
    end

    test "a document path resolves as the strategy reads it, relative or absolute", %{
      opts: opts
    } do
      relative = "priv/routing/classifier/prompt.md"
      absolute = Classifier.Document.shipped(:prompt)
      Classifier.Document.forget(relative)
      Classifier.Document.forget(absolute)

      # A release's working directory is not the application's: a relative
      # path is read from the application's own directory when it lacks it.
      elsewhere = Path.join(System.tmp_dir!(), "ixway-readiness-#{System.unique_integer()}")
      File.mkdir_p!(elsewhere)
      cwd = File.cwd!()
      File.cd!(elsewhere)

      try do
        for path <- [relative, absolute] do
          result = Readiness.check(Classifier, %{opts | "prompt_file" => path}, profile())
          refute :document_unreadable in codes(result), path
        end

        result =
          Readiness.check(Classifier, %{opts | "prompt_file" => "priv/nope.md"}, profile())

        assert :document_unreadable in codes(result)
      after
        File.cd!(cwd)
        File.rm_rf!(elsewhere)
      end
    end

    test "an unreadable prompt file and an unserved judge model are named", %{opts: opts} do
      opts = %{opts | "prompt_file" => "/nonexistent/prompt.md", "model" => "nobody-serves-this"}
      result = Readiness.check(Classifier, opts, profile())

      assert result.status == :cannot_decide
      assert :document_unreadable in codes(result)
      assert :judge_model_unserved in codes(result)
    end
  end

  test "Escalation declines while its call is off" do
    opts = %{"model" => "smart-model", "prompt_file" => Classifier.Document.shipped(:prompt)}

    result = Readiness.check(Escalation, Map.put(opts, "call", "off"), profile())
    assert result.status == :cannot_decide
    assert codes(result) == [:call_off]

    result = Readiness.check(Escalation, Map.put(opts, "call", "deferred"), profile())
    assert result.status == :limited
    assert codes(result) == [:first_request]
  end

  describe "Escalation" do
    setup do
      %{
        opts: %{
          "model" => "smart-model",
          "prompt_file" => Classifier.Document.shipped(:prompt),
          "call" => "deferred"
        }
      }
    end

    test "an empty class reads as a fallback, not as the other class leading", %{opts: opts} do
      result = Readiness.check(Escalation, opts, profile(%{"targets" => [@fast]}))
      assert [reason] = Enum.filter(result.reasons, &(&1.code == :no_capable_model))
      assert reason.text =~ "an escalated session falls back to declared order"

      result = Readiness.check(Escalation, opts, profile(%{"targets" => [@smart]}))
      assert [reason] = Enum.filter(result.reasons, &(&1.code == :no_efficient_model))
      assert reason.text =~ "a session not yet escalated falls back to declared order"

      refute Enum.any?(result.reasons, &(&1.text =~ "other class leads"))
    end

    test "with the pin on, a session stays on Starts on and never escalates", %{opts: opts} do
      assert [%{code: :pinned_never_escalates, text: text}] =
               Readiness.check(Escalation, opts, profile(%{"pin" => true})).notes

      assert text =~ "never escalates"
    end
  end

  describe "with capture off" do
    setup do
      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.put(Application.get_env(:ixway, Ixway.Gateway), :raw_capture, false)
      )

      {:ok, judge} = JudgeConfig.profile(%{"provider" => "typesafe"})
      {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => judge})
      on_exit(fn -> :ets.delete(SettingsCache.table(), JudgeConfig.setting()) end)
      :ok
    end

    test "each deferred judge says it reads requests from memory, and what that costs" do
      prompt = Classifier.Document.shipped(:prompt)
      card = Classifier.Document.shipped(:card)
      judge = %{"model" => "smart-model", "prompt_file" => prompt, "card_file" => card}

      for {module, opts} <- [
            {SystemOne, %{"profile" => "judge"}},
            {Classifier, Map.put(judge, "call", "deferred")},
            {Escalation, Map.put(judge, "call", "deferred")},
            {External, %{"route_id" => "auto", "call" => "advisory"}}
          ] do
        notes = Readiness.check(module, opts, profile()).notes
        assert [note] = Enum.filter(notes, &(&1.code == :judged_from_memory)), inspect(module)
        assert note.text =~ "from memory"
        assert note.text =~ "cannot be judged again offline"
      end
    end

    test "a judge on the request path reads the live body and is not noted" do
      prompt = Classifier.Document.shipped(:prompt)
      card = Classifier.Document.shipped(:card)
      judge = %{"model" => "smart-model", "prompt_file" => prompt, "card_file" => card}

      for {module, opts} <- [
            {Classifier, Map.put(judge, "call", "blocking")},
            {External, %{"route_id" => "auto", "call" => "inline"}}
          ] do
        refute Enum.any?(
                 Readiness.check(module, opts, profile()).notes,
                 &(&1.code == :judged_from_memory)
               )
      end
    end
  end

  describe "System One" do
    setup do
      {:ok, judge} = JudgeConfig.profile(%{"provider" => "typesafe"})
      {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => judge})
      on_exit(fn -> :ets.delete(SettingsCache.table(), JudgeConfig.setting()) end)
      %{judge: judge}
    end

    test "names a judge that is not configured" do
      result = Readiness.check(SystemOne, %{"profile" => "missing"}, profile())
      assert result.status == :cannot_decide
      assert codes(result) == [:judge_missing, :first_request]
      assert hd(result.reasons).fix == :judges
    end

    test "decides from a later request once its judge is enabled" do
      result = Readiness.check(SystemOne, %{"profile" => "judge"}, profile())
      assert result.status == :limited
      assert codes(result) == [:first_request]
    end

    test "an empty class says what System One does without it" do
      result =
        Readiness.check(SystemOne, %{"profile" => "judge"}, profile(%{"targets" => [@fast]}))

      assert [reason] = Enum.filter(result.reasons, &(&1.code == :no_capable_model))
      assert reason.text =~ "falls back to the Without evidence order"

      result =
        Readiness.check(SystemOne, %{"profile" => "judge"}, profile(%{"targets" => [@smart]}))

      assert [reason] = Enum.filter(result.reasons, &(&1.code == :no_efficient_model))
      assert reason.text =~ "no answer is judged"
    end

    test "with the pin on, it never moves a session" do
      assert [%{code: :pinned_first_request_falls_back}] =
               Readiness.check(SystemOne, %{"profile" => "judge"}, profile(%{"pin" => true})).notes
    end

    test "a disabled judge, a cloud judge on a local profile and missing cards", %{judge: judge} do
      {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => %{judge | "enabled" => false}})
      result = Readiness.check(SystemOne, %{"profile" => "judge"}, profile())
      assert :judge_disabled in codes(result)

      {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => judge})

      result =
        Readiness.check(
          SystemOne,
          %{"profile" => "judge", "purpose" => "task"},
          profile(%{"residency" => "local_only"})
        )

      assert result.status == :cannot_decide
      assert :judge_residency in codes(result)
      assert :cards_missing in codes(result)
    end
  end

  test "a per-turn strategy notes that the session pin limits it to the first request" do
    assert [%{code: :pinned}] =
             Readiness.check(Stage, Readiness.defaults(Stage), profile(%{"pin" => true})).notes

    assert [] = Readiness.check(Declared, %{}, profile(%{"pin" => true})).notes
  end

  test "each model reports its class, whether it is enabled, priced and cooling" do
    assert [fast, smart] = Readiness.targets(profile())

    assert %{class: :standard, enabled: true, price: :unpriced, cooling_ms: 0, latency: nil} =
             fast

    assert smart.class == :frontier

    assert [%{enabled: false, class: nil}] =
             Readiness.targets(profile(%{"targets" => [%{"backend" => "gone", "model" => "x"}]}))
  end

  test "all/2 answers for every shipped strategy" do
    assert map_size(Readiness.all(profile())) == 12
  end

  describe "Task intent" do
    @lane %{"name" => "ui", "targets" => [@fast]}
    @judged %{"name" => "ui", "definition" => "Front-end work.", "targets" => [@fast]}

    setup do
      on_exit(fn -> :ets.delete(SettingsCache.table(), JudgeConfig.setting()) end)
    end

    test "needs tasks before readiness can be read" do
      assert %{status: :needs_options} =
               Readiness.check(TaskIntent, Readiness.defaults(TaskIntent), profile())
    end

    test "decides with limits: only a stated task or a sub-agent takes a lane" do
      result = Readiness.check(TaskIntent, %{"tasks" => [@lane]}, profile())
      assert result.status == :limited
      assert codes(result) == [:task_stated_only]
      assert result.notes == []
    end

    test "a task naming a model outside the profile cannot decide" do
      lane = %{"name" => "ui", "targets" => [%{"backend" => "cloud", "model" => "absent"}]}
      result = Readiness.check(TaskIntent, %{"tasks" => [lane]}, profile())
      assert result.status == :cannot_decide
      assert :task_target_outside in codes(result)
    end

    test "notes blocking without a judge, and the per-task pin" do
      opts = %{"tasks" => [@lane], "discovery" => "blocking"}
      notes = Readiness.check(TaskIntent, opts, profile()).notes
      assert Enum.map(notes, & &1.code) == [:task_blocking_without_judge]

      notes = Readiness.check(TaskIntent, %{"tasks" => [@lane]}, profile(%{"pin" => true})).notes
      assert Enum.map(notes, & &1.code) == [:task_pinned]
    end

    test "a named judge must exist, be on and be allowed for the profile's location" do
      opts = %{"tasks" => [@judged], "judge" => "judge"}
      assert codes(Readiness.check(TaskIntent, opts, profile())) == [:judge_missing]

      {:ok, judge} = JudgeConfig.profile(%{"provider" => "typesafe", "enabled" => false})
      {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => judge})
      result = Readiness.check(TaskIntent, opts, profile(%{"residency" => "local_only"}))
      assert result.status == :cannot_decide
      assert codes(result) == [:judge_disabled, :judge_residency, :first_request]
    end

    test "a usable judge decides with limits: first requests wait for a judgment" do
      {:ok, judge} = JudgeConfig.profile(%{"provider" => "typesafe"})
      {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => judge})

      result = Readiness.check(TaskIntent, %{"tasks" => [@judged], "judge" => "judge"}, profile())
      assert result.status == :limited
      assert codes(result) == [:first_request]

      off = %{"tasks" => [@judged], "judge" => "judge", "discovery" => "off"}
      assert codes(Readiness.check(TaskIntent, off, profile())) == [:task_stated_only]

      only_subagent = %{
        "tasks" => [%{"name" => "subagent", "targets" => [@fast]}],
        "judge" => "judge"
      }

      assert :task_nothing_to_judge in codes(
               Readiness.check(TaskIntent, only_subagent, profile())
             )
    end

    test "blocking discovery explains the default wait and the fallback when disabled" do
      {:ok, judge} = JudgeConfig.profile(%{"provider" => "typesafe"})
      {:ok, _} = Settings.put(JudgeConfig.setting(), %{"judge" => judge})
      opts = %{"tasks" => [@judged], "judge" => "judge", "discovery" => "blocking"}
      key = TaskIntent.on_path_setting()

      assert {:ok, %{value: true, source: :default}} = Settings.resolve(key)

      assert %{status: :ready, reasons: [], notes: [note]} =
               Readiness.check(TaskIntent, opts, profile())

      assert note.code == :task_blocking_latency
      assert note.text =~ "#{TaskIntent.blocking_timeout_ms()} ms"

      on_exit(fn -> SettingsCache.delete(key) end)
      assert {:ok, _} = Settings.put(key, false)
      assert %{status: :limited, reasons: [reason]} = Readiness.check(TaskIntent, opts, profile())
      assert reason.code == :blocking_without_consent
      assert reason.fix == :task_intent_consent
      assert reason.text =~ "Allow blocking task judging is off"
      assert reason.text =~ "fallback"
    end
  end

  test "every reason links a guide section that exists" do
    results = [
      Readiness.check(Live, %{"objective" => "cost"}, profile()),
      Readiness.check(Economic, %{}, profile()),
      Readiness.check(CapabilityStrategy, %{"task_class" => "code_edit"}, profile()),
      Readiness.check(CapabilityStrategy, %{}, profile()),
      Readiness.check(CacheShadow, %{}, profile()),
      Readiness.check(
        Classifier,
        %{"call" => "blocking", "model" => "x", "prompt_file" => "/nope", "card_file" => "/n"},
        profile(%{"pin" => true})
      ),
      Readiness.check(Classifier, %{"call" => "deferred", "model" => "smart-model"}, profile()),
      Readiness.check(Escalation, %{"model" => "x", "prompt_file" => "/nope"}, profile()),
      Readiness.check(Escalation, %{"call" => "deferred", "model" => "x"}, profile()),
      Readiness.check(SystemOne, %{"profile" => "missing"}, profile()),
      Readiness.check(Stage, %{}, profile(%{"targets" => [@fast]})),
      Readiness.check(Pool, %{"objective" => "remaining_quota"}, profile()),
      Readiness.check(External, %{"route_id" => "a"}, profile()),
      Readiness.check(
        TaskIntent,
        %{
          "tasks" => [%{"name" => "ui", "targets" => [%{"backend" => "x", "model" => "y"}]}],
          "judge" => "judge",
          "discovery" => "blocking"
        },
        profile(%{"pin" => true})
      )
    ]

    reasons = for result <- results, reason <- result.reasons ++ result.notes, do: reason
    assert length(reasons) > 15

    for reason <- reasons do
      assert %{id: id} = Ixway.Docs.section(reason.doc), inspect(reason)
      assert id == reason.doc
    end
  end
end
