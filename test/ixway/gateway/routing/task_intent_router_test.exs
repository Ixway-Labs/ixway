defmodule Ixway.Gateway.Routing.TaskIntentRouterTest do
  @moduledoc """
  Task intent through the router: the hard filters still run first, the
  requested-tier floor still comes back on a fallback, and the session pin is
  kept per task under enforcement only. Drives the Registry's shared
  topology and the pin table, so it cannot run async.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.{Intent, IntentSessions, Registry, Router, RoutingScorer}
  alias Ixway.Gateway.Routing.{Declared, TaskIntent}

  @claude %{backend: "anthropic", model: "claude-std"}
  @gpt %{backend: "openai", model: "gpt-big"}
  @qwen %{backend: "local", model: "qwen"}
  @pool [@claude, @gpt, @qwen]

  @backends [
    %{
      id: "anthropic",
      dialect: :anthropic,
      base_url: "https://api.anthropic.com",
      engine: :cloud,
      models: ["claude-std"],
      priority: 10
    },
    %{
      id: "openai",
      dialect: :openai_chat,
      base_url: "https://api.openai.com",
      engine: :cloud,
      models: ["gpt-big"],
      priority: 20
    },
    %{
      id: "local",
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:11434",
      engine: :ollama,
      models: ["qwen"],
      priority: 30
    }
  ]

  @capabilities [
    %{backend: "anthropic", model: "claude-std", class: :standard, capabilities: [:completion]},
    %{backend: "openai", model: "gpt-big", class: :frontier, capabilities: [:completion]},
    %{backend: "local", model: "qwen", class: :standard, capabilities: [:completion]}
  ]

  @tasks [
    %{name: "architecture", definition: "Designing systems.", targets: [@gpt]},
    %{name: "ui", definition: "Front-end work.", targets: [@qwen, @claude]},
    %{name: "subagent", targets: [@qwen]}
  ]

  @name "ixway/tasks"

  setup do
    original = Application.fetch_env(:ixway, Ixway.Gateway)
    IntentSessions.reset()
    RoutingScorer.reset()

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
      IntentSessions.reset()
      RoutingScorer.reset()
    end)

    :ok
  end

  defp configure(fields \\ []) do
    intent =
      Map.merge(
        %{
          name: @name,
          capability: :standard,
          targets: @pool,
          strategy: {TaskIntent, [tasks: @tasks]},
          mode: :enforce
        },
        Map.new(fields)
      )

    Application.put_env(:ixway, Ixway.Gateway,
      backends: @backends,
      intents: [intent],
      declared_capabilities: @capabilities
    )

    :ok = Registry.reload()
  end

  defp route(opts) do
    {header, opts} = Keyword.pop(opts, :task)
    {agent, opts} = Keyword.pop(opts, :agent)

    Router.route(
      @name,
      Keyword.put(
        opts,
        :task_signals,
        TaskIntent.signals(header, agent, nil, agent_header: :claude_code)
      )
    )
  end

  defp session, do: "task-#{System.unique_integer([:positive])}"

  describe "a lane across providers" do
    test "each stated task dispatches its own provider's model" do
      configure(pin: false)

      assert {:ok, decision} = route(task: "architecture", session_id: session())
      assert decision.selected == @gpt
      assert decision.reason == :strategy
      assert decision.strategy.replay.pin_scope == "architecture"

      assert {:ok, decision} = route(task: "ui", session_id: session())
      assert decision.selected == @qwen
      assert decision.candidates == [@qwen, @claude, @gpt]
    end

    test "the header outranks the agent signal, which takes subagent" do
      configure(pin: false)

      assert {:ok, decision} = route(task: "architecture", agent: "agent-1")
      assert decision.selected == @gpt
      assert decision.strategy.replay.feature_values["source"] == "header"

      assert {:ok, decision} = route(agent: "agent-1")
      assert decision.selected == @qwen
      assert decision.strategy.replay.feature_values["source"] == "agent"
    end

    test "an unknown or malformed header routes declared order, recorded without its value" do
      configure(pin: false)

      for value <- ["billing", "not a task!"] do
        assert {:ok, decision} = route(task: value)
        assert decision.selected == @claude
        assert decision.strategy.replay.fallback == "unknown_explicit_task"
        refute inspect(decision.strategy) =~ "billing"
        refute inspect(decision.strategy) =~ "not a task"
      end
    end
  end

  describe "hard filters and floors are untouched" do
    test "a task cannot re-admit a target a hard filter excluded" do
      configure(pin: false)

      constraints = %{
        capability: :standard,
        residency: :local_only,
        slo_ms: nil,
        max_cost_per_mtok: nil,
        required_capabilities: []
      }

      assert {:ok, decision} = route(task: "architecture", intent_constraints: constraints)

      assert decision.candidates == [@qwen]
      assert decision.selected == @qwen
      assert decision.strategy.replay.fallback == "targets_unavailable"
      assert Enum.any?(decision.excluded, &(&1.target == @gpt))
      refute @gpt in decision.strategy.ranked
    end

    test "the class floor applies before the lane, so a lane below it is unavailable" do
      configure(pin: false, capability: :frontier)

      assert {:ok, decision} = route(task: "ui")
      assert decision.candidates == [@gpt]
      assert decision.strategy.replay.fallback == "targets_unavailable"
    end

    test "a fallback under requested_tier: :hint reinstates the requested floor" do
      configure(pin: false, requested_tier: :hint)

      assert {:ok, decision} = route_hint(nil, :frontier)
      assert decision.strategy.replay.fallback == "no_label"
      assert decision.constraints.floor_reinstated == "no_label"
      assert decision.candidates == [@gpt]

      # A stated task decided, so the hint is honoured and the lane's
      # standard model answers the frontier-class request.
      assert {:ok, decision} = route_hint("ui", :frontier)
      assert decision.strategy.replay.fallback == nil
      refute Map.has_key?(decision.constraints, :floor_reinstated)
      assert decision.selected == @qwen
    end

    # The counterpart: under the default `requested_tier: :floor` the
    # requested class filters before any strategy runs, so a label naming a
    # lane below it has nothing to move.
    test "under requested_tier: :floor a stated task cannot go below the requested class" do
      configure(pin: false)

      assert {:ok, decision} = route_hint("ui", :frontier)
      assert decision.constraints.capability == :frontier
      assert decision.candidates == [@gpt]
      assert decision.selected == @gpt
      assert decision.strategy.replay.fallback == "targets_unavailable"
    end

    test "cooldowns still apply after the lane" do
      configure(pin: false)
      :ok = Registry.cooldown("openai", 60_000)

      assert {:ok, decision} = route(task: "architecture")
      assert decision.strategy.ranked |> hd() == @gpt
      assert decision.selected == @claude
      assert Enum.any?(decision.excluded, &(&1.reason == :cooldown and &1.target == @gpt))
    end
  end

  describe "the session pin, per task" do
    test "one session holds a pin per task, and an unlabelled request the ordinary one" do
      configure()
      session = session()

      assert {:ok, ui} = route(task: "ui", session_id: session)
      assert {:ok, arch} = route(task: "architecture", session_id: session)
      assert {:ok, plain} = route(session_id: session)

      assert ui.selected == @qwen
      assert arch.selected == @gpt
      assert plain.selected == @claude

      assert {:ok, @qwen} = IntentSessions.lookup(session, @name, "ui")
      assert {:ok, @gpt} = IntentSessions.lookup(session, @name, "architecture")
      assert {:ok, @claude} = IntentSessions.lookup(session, @name)

      assert ui.feature_values.intent_pin == %{status: :new, target: @qwen, scope: "ui"}
      assert plain.feature_values.intent_pin == %{status: :new, target: @claude}

      assert {:ok, again} = route(task: "ui", session_id: session)
      assert again.selected == @qwen
      assert again.feature_values.intent_pin.status == :pinned
    end

    test "within a task the pin wins over a later, different ranking" do
      configure()
      session = session()
      assert {:ok, %{selected: @qwen}} = route(task: "ui", session_id: session)

      # The operator reorders the lane; the session keeps its first choice.
      tasks = List.update_at(@tasks, 1, &%{&1 | targets: [@claude, @qwen]})
      configure(strategy: {TaskIntent, [tasks: tasks]})

      assert {:ok, decision} = route(task: "ui", session_id: session)
      assert hd(decision.strategy.ranked) == @claude
      assert decision.selected == @qwen
      assert decision.reason == :session_pin
    end

    test "a fallback, shadow mode, an observe-only key and an internal key keep the ordinary pin" do
      configure()
      session = session()
      assert {:ok, decision} = route(task: "billing", session_id: session)
      assert decision.selected == @claude
      assert :none = IntentSessions.lookup(session, @name, "billing")
      assert {:ok, @claude} = IntentSessions.lookup(session, @name)

      configure(mode: :shadow)
      session = session()
      assert {:ok, decision} = route(task: "architecture", session_id: session)
      assert hd(decision.strategy.ranked) == @gpt
      assert decision.selected == @claude
      assert decision.reason == :declared_order
      assert :none = IntentSessions.lookup(session, @name, "architecture")
      assert {:ok, @claude} = IntentSessions.lookup(session, @name)

      configure()
      session = session()

      assert {:ok, decision} =
               route(task: "architecture", session_id: session, observe_only: true)

      assert decision.selected == @claude
      assert :none = IntentSessions.lookup(session, @name, "architecture")

      session = session()

      assert {:ok, decision} =
               route(task: "architecture", session_id: session, key_role: "routing")

      assert decision.selected == @claude
      assert decision.strategy.replay.fallback == "internal_request"
      assert {:ok, @claude} = IntentSessions.lookup(session, @name)
    end

    test "preview reads the task's pin without creating one; a quote commits to it" do
      configure()
      session = session()

      opts = [session_id: session, task_signals: TaskIntent.signals("ui", nil, nil)]
      assert {:ok, preview} = Router.preview(@name, opts)
      assert preview.selected == @qwen
      assert :none = IntentSessions.lookup(session, @name, "ui")

      assert {:ok, %{selected: @qwen}} = route(task: "ui", session_id: session)

      # The lane changes; the preview still reads the pin the task holds.
      tasks = List.update_at(@tasks, 1, &%{&1 | targets: [@claude, @qwen]})
      configure(strategy: {TaskIntent, [tasks: tasks]})
      assert {:ok, preview} = Router.preview(@name, opts)
      assert preview.selected == @qwen

      {:ok, intent} = Registry.intent(@name)
      quote_session = session()
      quote_opts = Keyword.put(opts, :session_id, quote_session)
      assert {:ok, quoted} = Router.preview(@name, quote_opts)
      assert quoted.selected == @claude
      assert {:ok, ^quoted} = Router.commit_quote_pin(quoted, intent, quote_session)
      assert {:ok, @claude} = IntentSessions.lookup(quote_session, @name, "ui")
      assert :none = IntentSessions.lookup(quote_session, @name)

      # An observe-only key shadows the strategy, so its quote commits the
      # ordinary pin even though the intent it is handed says enforce.
      observed = session()
      observed_opts = Keyword.merge(opts, session_id: observed, observe_only: true)
      assert {:ok, quoted} = Router.preview(@name, observed_opts)
      assert {:ok, ^quoted} = Router.commit_quote_pin(quoted, intent, observed)
      assert {:ok, @claude} = IntentSessions.lookup(observed, @name)
      assert :none = IntentSessions.lookup(observed, @name, "ui")
    end
  end

  describe "without the strategy or the header" do
    test "a request without the header routes as before under task intent" do
      configure(pin: false)
      assert {:ok, decision} = route([])
      assert decision.selected == @claude
      assert decision.candidates == @pool
      assert decision.strategy.replay.fallback == "no_label"
    end

    test "a profile without task intent ignores the header entirely" do
      configure(strategy: {Declared, []})
      with_session = session()
      without_session = session()

      assert {:ok, with_header} = route(task: "architecture", session_id: with_session)
      assert {:ok, without} = Router.route(@name, session_id: without_session)

      # The same decision but for its id and timing: the header reached
      # nothing that records or routes.
      assert comparable(with_header) == comparable(without)
      assert with_header.selected == @claude
      assert with_header.feature_values.intent_pin == %{status: :new, target: @claude}
      assert {:ok, @claude} = IntentSessions.lookup(with_session, @name)
      assert :none = IntentSessions.lookup(with_session, @name, "architecture")
    end
  end

  defp comparable(decision) do
    decision
    |> Map.from_struct()
    |> Map.drop([:decision_id])
    |> Map.update!(:feature_values, &Map.delete(&1, :routing_us))
  end

  # What the plug passes on a default-intent request (see RouterTest).
  defp route_hint(task, requested_class) do
    {:ok, intent} = Registry.intent(@name)
    {:ok, overrides} = Intent.parse_headers(%{})
    constraints = Intent.constraints(intent, overrides, [], requested_class)

    Router.route(@name,
      session_id: session(),
      intent_constraints: constraints,
      task_signals: TaskIntent.signals(task, nil, nil)
    )
  end
end
