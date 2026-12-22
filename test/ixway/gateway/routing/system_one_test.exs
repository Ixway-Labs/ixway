defmodule Ixway.Gateway.Routing.SystemOneTest do
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.{Intent, Registry, Router}
  alias Ixway.Gateway.Routing.{Classifier.Ask, SystemOne, SystemOne.Cache}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Routing.Intelligence.Config
  @small %{backend: "fixture", model: "small"}
  @large %{backend: "fixture", model: "large"}

  setup do
    snapshot = Registry.snapshot()
    old = :ets.lookup(SettingsCache.table(), Config.setting())
    old_config = Application.get_env(:ixway, Ixway.Gateway)
    Cache.reset()
    Cache.ready(Process.whereis(Cache))
    {:ok, profile} = Config.profile(%{"provider" => "typesafe"})
    {:ok, _} = Settings.put(Config.setting(), %{"judge" => profile})
    opts = [profile: "judge", purpose: "task", fallback: "declared"]

    intent = %Intent{
      name: "ixway/judge",
      capability: :standard,
      mode: :enforce,
      pin: false,
      targets: [@large, @small],
      strategy: {SystemOne, opts}
    }

    context = %{
      intent: intent,
      session_id: "session",
      virtual_key_id: "owner",
      key_role: nil,
      parsed_body: body(),
      candidate_states: states(),
      prices: fn -> %{} end,
      request: %{}
    }

    on_exit(fn ->
      Cache.reset()
      Registry.restore(snapshot)
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))

      if old_config,
        do: Application.put_env(:ixway, Ixway.Gateway, old_config),
        else: Application.delete_env(:ixway, Ixway.Gateway)
    end)

    %{profile: profile, opts: opts, ctx: context}
  end

  test "escalation tiers must be distinct", %{opts: opts} do
    assert :ok = SystemOne.validate_opts(opts)
    assert {:error, _} = SystemOne.validate_opts(Keyword.put(opts, :capable, :standard))
  end

  test "scoped evidence, freshness and pure threshold replay", %{
    profile: profile,
    opts: opts,
    ctx: ctx
  } do
    put_task(ctx, opts, profile)
    assert {:ranked, [@small, @large], replay} = SystemOne.rank(ctx, ctx.intent.targets, opts)
    assert replay.fallback == nil
    recorded = replay |> Jason.encode!() |> Jason.decode!()
    Cache.reset()

    assert {:ranked, [@small, @large], _} =
             SystemOne.replay(recorded, ctx, ctx.intent.targets, opts)

    assert {:ranked, [@large, @small], higher} =
             SystemOne.replay(recorded, ctx, ctx.intent.targets, Keyword.put(opts, :threshold, 1))

    assert higher.fallback == "no_qualified_candidate"
    Cache.ready(Process.whereis(Cache))
    put_task(ctx, opts, profile, System.system_time(:millisecond) - profile["max_age_ms"] - 1)
    assert {:ranked, [@large, @small], stale} = SystemOne.rank(ctx, ctx.intent.targets, opts)
    assert stale.fallback == "no_evidence"
    put_task(ctx, opts, profile)

    for changed <- [
          %{ctx | virtual_key_id: "other"},
          %{ctx | session_id: "other"},
          %{
            ctx
            | parsed_body: %{"messages" => [%{"role" => "user", "content" => "Different task"}]}
          }
        ] do
      assert {:ranked, [@large, @small], missing} =
               SystemOne.rank(changed, ctx.intent.targets, opts)

      assert missing.fallback != nil
    end
  end

  test "recorded Stage fallback ignores later Stage settings", %{opts: opts, ctx: ctx} do
    opts = Keyword.put(opts, :fallback, "stage")
    assert {:ranked, [@small, @large], original} = SystemOne.rank(ctx, ctx.intent.targets, opts)
    assert original.fallback == "none"
    old = :ets.lookup(SettingsCache.table(), "routing.stage.picker")

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "routing.stage.picker")
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
    end)

    {:ok, _} = Settings.put("routing.stage.picker", "capable_first")
    assert {:ranked, [@large, @small], _changed} = SystemOne.rank(ctx, ctx.intent.targets, opts)
    recorded = original |> Jason.encode!() |> Jason.decode!()

    assert {:ranked, [@small, @large], replayed} =
             SystemOne.replay(recorded, ctx, ctx.intent.targets, opts)

    assert replayed.fallback == "none"
  end

  test "media anywhere in the conversation cannot reuse a text-only cache entry", %{
    profile: profile,
    opts: opts,
    ctx: ctx
  } do
    put_task(ctx, opts, profile)

    media = %{
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "Add two and two"},
            %{"type" => "input_image", "image_url" => "data:image/png;base64,fixture"}
          ]
        }
      ]
    }

    # A screenshot returned by a tool, one level inside the tool result.
    tool_image = %{
      "messages" => [
        %{"role" => "user", "content" => "Add two and two"},
        %{
          "role" => "user",
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "t1",
              "content" => [%{"type" => "image", "source" => %{"type" => "base64"}}]
            }
          ]
        }
      ]
    }

    too_many_parts = %{
      "messages" => [
        %{"role" => "user", "content" => "Add two and two"},
        %{"role" => "assistant", "content" => List.duplicate(%{"type" => "text"}, 50_001)}
      ]
    }

    for parsed <- [media, tool_image, too_many_parts] do
      assert {:ranked, [@large, @small], %{fallback: "ask_unavailable"}} =
               SystemOne.rank(%{ctx | parsed_body: parsed}, ctx.intent.targets, opts)
    end
  end

  test "a long agent conversation with large tool schemas still reads its ask", %{
    profile: profile,
    opts: opts,
    ctx: ctx
  } do
    put_task(ctx, opts, profile)

    # Revision 1 refused any body past 2,048 JSON nodes, which a long session
    # passes in its tool schemas and history alone.
    schema = %{
      "type" => "object",
      "properties" => Map.new(1..300, &{"p#{&1}", %{"type" => "string"}})
    }

    turns =
      Enum.flat_map(1..400, fn n ->
        [
          %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{"id" => "c#{n}", "type" => "function", "function" => %{"name" => "read"}}
            ]
          },
          %{"role" => "tool", "tool_call_id" => "c#{n}", "content" => "ok"}
        ]
      end)

    long = %{
      "tools" => [
        %{"type" => "function", "function" => %{"name" => "read", "parameters" => schema}}
      ],
      "messages" => [hd(body()["messages"]) | turns]
    }

    assert {:ranked, [@small, @large], %{fallback: nil}} =
             SystemOne.rank(%{ctx | parsed_body: long}, ctx.intent.targets, opts)
  end

  test "profiles and target keys have stable cross-boundary identity", %{
    profile: profile,
    opts: opts,
    ctx: ctx
  } do
    strings = Enum.map(ctx.intent.targets, &%{"backend" => &1.backend, "model" => &1.model})
    generation = SystemOne.generation(ctx.intent, opts, profile, "owner", ctx.intent.targets)

    assert generation ==
             SystemOne.generation(ctx.intent, Enum.reverse(opts), profile, "owner", strings)

    for changed <- [
          %{profile | "epoch" => "2"},
          %{profile | "model" => "other-pin"},
          %{profile | "enabled" => false}
        ] do
      refute generation ==
               SystemOne.generation(ctx.intent, opts, changed, "owner", ctx.intent.targets)
    end

    refute Config.target_id(%{backend: "a:b", model: "c"}) ==
             Config.target_id(%{backend: "a", model: "b:c"})
  end

  test "disabled, internal, empty asks and residency refusals do not consume evidence", %{
    profile: profile,
    opts: opts,
    ctx: ctx
  } do
    put_task(ctx, opts, profile)

    for changed <- [
          %{ctx | key_role: "routing"},
          %{ctx | parsed_body: %{}},
          %{ctx | intent: %{ctx.intent | residency: :local_only}}
        ] do
      assert {:ranked, [@large, @small], replay} =
               SystemOne.rank(changed, ctx.intent.targets, opts)

      assert replay.fallback != nil
    end

    {:ok, _} = Settings.put(Config.setting(), %{"judge" => %{profile | "enabled" => false}})

    assert {:ranked, _, %{fallback: "judge_disabled"}} =
             SystemOne.rank(ctx, ctx.intent.targets, opts)
  end

  test "with no judge configured, the strategy keeps declared order and names why", %{
    opts: opts,
    ctx: ctx
  } do
    {:ok, _} = Settings.put(Config.setting(), %{})

    assert {:ranked, [@large, @small], %{fallback: "profile_unavailable"}} =
             SystemOne.rank(ctx, ctx.intent.targets, opts)
  end

  test "router keeps requested-tier floor on cold evidence and session pins after a decision", %{
    profile: profile,
    opts: opts
  } do
    config = [
      backends: [
        %{
          id: "fixture",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["small", "large"]
        }
      ],
      declared_capabilities: [
        %{backend: "fixture", model: "small", class: :standard, capabilities: [:completion]},
        %{backend: "fixture", model: "large", class: :frontier, capabilities: [:completion]}
      ],
      intents: [
        %{
          name: "ixway/judge",
          capability: :standard,
          mode: :enforce,
          pin: true,
          requested_tier: :hint,
          targets: [@small, @large],
          strategy: {SystemOne, opts}
        }
      ]
    ]

    Application.put_env(:ixway, Ixway.Gateway, config)
    :ok = Registry.reload()
    {:ok, intent} = Registry.intent("ixway/judge")
    session = Ecto.UUID.generate()
    {:ok, overrides} = Intent.parse_headers(%{})

    route_opts = [
      intent: intent,
      intent_constraints: Intent.constraints(intent, overrides, [], :frontier),
      session_id: session,
      virtual_key_id: "owner",
      parsed_body: body()
    ]

    assert {:ok, initial} = Router.route("large", route_opts)
    assert initial.selected == @large
    ctx = %{intent: intent, virtual_key_id: "owner", session_id: session}
    put_task(ctx, opts, profile)
    assert {:ok, pinned} = Router.route("large", route_opts)
    assert pinned.selected == @large
    assert hd(pinned.strategy.ranked) == @small
    refute pinned.strategy.agrees
  end

  defp put_task(ctx, opts, profile, at \\ System.system_time(:millisecond)) do
    {:ok, ask} = Ask.from_body(body())

    generation =
      SystemOne.generation(ctx.intent, opts, profile, ctx.virtual_key_id, ctx.intent.targets)

    key =
      SystemOne.cache_key(
        ctx.virtual_key_id,
        ctx.session_id,
        ctx.intent.name,
        generation,
        SystemOne.ask_hash(ask)
      )

    Cache.put(key, %{
      "task" => %{
        "evaluated_at_ms" => at,
        "order" => [at, "id"],
        "answers" => %{
          Config.target_id(@small) => %{"noul" => 0.98},
          Config.target_id(@large) => %{"noul" => 0.6},
          "work_kind" => %{"choice" => "bounded"}
        }
      }
    })
  end

  defp body, do: %{"messages" => [%{"role" => "user", "content" => "Add two and two"}]}

  defp states,
    do: [
      %{"backend" => "fixture", "model" => "small", "capability_class" => "standard"},
      %{"backend" => "fixture", "model" => "large", "capability_class" => "frontier"}
    ]
end
