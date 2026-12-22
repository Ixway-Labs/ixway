defmodule Ixway.Gateway.Routing.EscalationRouterTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.{Intent, IntentSessions, Registry, Router, RoutingScorer}
  alias Ixway.Gateway.Routing.Classifier.Document
  alias Ixway.Gateway.Routing.Escalation
  alias Ixway.Gateway.Routing.Escalation.Cache

  @efficient %{backend: "local", model: "small"}
  @capable %{backend: "cloud", model: "large"}
  @targets [@capable, @efficient]
  @strategy_opts [
    model: "judge",
    prompt_file: "priv/routing/escalation/prompt.md",
    call: :deferred,
    client: __MODULE__.Client
  ]

  defmodule Client do
    def judge(_answer, _opts), do: {:ok, %{verdict: "unknown", request_id: nil}}
    def validate_config, do: :ok
  end

  setup do
    original = Application.fetch_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
      IntentSessions.reset()
      RoutingScorer.reset()
      Cache.reset()
    end)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "local",
          dialect: :anthropic,
          base_url: "http://127.0.0.1:11434",
          engine: :ollama,
          models: ["small"],
          priority: 10
        },
        %{
          id: "cloud",
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          engine: :cloud,
          models: ["large"],
          priority: 20
        }
      ],
      aliases: [],
      intents: [],
      declared_capabilities: [
        %{backend: "local", model: "small", class: :standard, capabilities: [:completion]},
        %{backend: "cloud", model: "large", class: :frontier, capabilities: [:completion]}
      ],
      intent_mappings: []
    )

    :ok = Registry.reload()
    IntentSessions.reset()
    RoutingScorer.reset()
    Cache.reset()
    Cache.ready()

    :ok
  end

  test "shadow records efficient-first while preserving capable-first dispatch" do
    configure(mode: :shadow, requested_tier: :floor, pin: false)

    assert {:ok, decision} = Router.route("ixway/escalate", session_id: "shadow")

    assert decision.selected == @capable
    assert decision.reason == :declared_order
    assert Enum.map(decision.strategy.ranked, & &1.model) == ["small", "large"]
    assert decision.strategy.replay.verdict == :efficient
    assert decision.strategy.replay.decision_source == :initial_efficient
    refute decision.strategy.agrees
  end

  test "enforce plus a hint dispatches efficient, then a capable latch" do
    configure(mode: :enforce, requested_tier: :hint, pin: false)
    session = "enforced"
    key_id = "key-a"

    assert {:ok, initial} = route_hint(session, key_id)
    assert initial.selected == @efficient
    assert initial.reason == :strategy
    assert initial.strategy.replay.verdict == :efficient
    refute Map.has_key?(initial.constraints, :floor_reinstated)

    latch(session, key_id, "judgment-a")

    assert {:ok, later} = route_hint(session, key_id)
    assert later.selected == @capable
    assert later.reason == :strategy
    assert later.strategy.replay.verdict == :capable
    assert later.strategy.replay.feature_values.judgment_id == "judgment-a"
  end

  test "the virtual key id isolates otherwise identical generations" do
    configure(mode: :enforce, requested_tier: :hint, pin: false)
    session = "shared-session"
    latch(session, "key-a", "only-a")

    assert {:ok, key_a} = route_hint(session, "key-a")
    assert key_a.selected == @capable
    assert key_a.strategy.replay.feature_values.judgment_id == "only-a"

    assert {:ok, key_b} = route_hint(session, "key-b")
    assert key_b.selected == @efficient
    assert key_b.strategy.replay.verdict == :efficient
    refute Map.has_key?(key_b.strategy.replay.feature_values, :judgment_id)
  end

  test "answer@2 latches cannot route under custom-tool answer@3 evidence" do
    configure(mode: :enforce, requested_tier: :hint, pin: false)
    {:ok, intent} = Registry.intent("ixway/escalate")
    {:ok, prompt} = Document.fetch(@strategy_opts[:prompt_file])

    # The deployed answer@2 generation contract, kept literal so advancing
    # the projection cannot silently keep old latches active.
    legacy =
      {1, "key-a", "ask@6", "answer@2", prompt.revision, "judge", __MODULE__.Client, :standard,
       :frontier, "1", intent.mode, intent.targets}
      |> :erlang.term_to_binary()
      |> Document.revision()

    refute legacy == Escalation.revision(intent, @strategy_opts, "key-a")
    assert :ok = Cache.put("custom-session", intent.name, legacy, %{judgment_id: "old-answer"})
    assert {:ok, decision} = route_hint("custom-session", "key-a")
    assert decision.selected == @efficient
    assert decision.strategy.replay.decision_source == :initial_efficient
  end

  test "unavailable state reinstates the requested frontier floor" do
    configure(mode: :enforce, requested_tier: :hint, pin: false)
    Cache.reset()

    assert {:ok, decision} = route_hint("unavailable", "key")

    assert decision.strategy.replay.fallback == :state_unavailable
    assert decision.constraints.floor_reinstated == :state_unavailable
    assert decision.selected == @capable
    assert Enum.map(decision.candidates, & &1.model) == ["large"]
  end

  test "a session pin still outranks a later capable latch" do
    configure(mode: :enforce, requested_tier: :hint, pin: true)
    session = "pinned"
    key_id = "key"

    assert {:ok, initial} = route_hint(session, key_id)
    assert initial.selected == @efficient
    latch(session, key_id, "later")

    assert {:ok, later} = route_hint(session, key_id)
    assert later.selected == @efficient
    assert hd(later.strategy.ranked) == @capable
    refute later.strategy.agrees
  end

  defp configure(fields) do
    intent = %{
      name: "ixway/escalate",
      capability: :standard,
      latency: :interactive,
      residency: :any,
      targets: @targets,
      strategy: {Escalation, @strategy_opts},
      mode: Keyword.fetch!(fields, :mode),
      requested_tier: Keyword.fetch!(fields, :requested_tier),
      pin: Keyword.fetch!(fields, :pin)
    }

    config = Application.fetch_env!(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :intents, [intent]))
    assert :ok = Registry.reload()
  end

  defp route_hint(session, key_id) do
    {:ok, intent} = Registry.intent("ixway/escalate")
    {:ok, overrides} = Intent.parse_headers(%{})
    constraints = Intent.constraints(intent, overrides, [], :frontier)

    Router.route("ixway/escalate",
      session_id: session,
      virtual_key_id: key_id,
      intent_constraints: constraints
    )
  end

  defp latch(session, key_id, judgment_id) do
    {:ok, intent} = Registry.intent("ixway/escalate")
    generation = Escalation.revision(intent, @strategy_opts, key_id)
    assert :ok = Cache.put(session, intent.name, generation, %{judgment_id: judgment_id})
  end
end
