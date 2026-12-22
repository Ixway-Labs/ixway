defmodule Ixway.Ask.ConfigTest do
  @moduledoc """
  Ask resolves off with a named reason until every half is present, and
  the consent copy names the backend the routing table would actually
  pick (ADR-0069).
  """

  use Ixway.DataCase, async: false

  alias Ixway.Ask.Config
  alias Ixway.Gateway.{Capability, Intent, Keys, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}

  defmodule RequestOnlyStrategy do
    @behaviour Ixway.Gateway.Routing.Strategy

    @impl true
    def rank(_context, _candidates, opts) do
      send(opts[:test], :billed_request)
      :fallback
    end
  end

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "ask-remote",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["ask-remote-model", "ask-multiple"],
          priority: 10
        },
        %{
          id: "ask-local",
          dialect: :openai_chat,
          engine: :ollama,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["ask-local-model", "ask-multiple"],
          priority: 10
        },
        %{
          id: "ask-lan",
          dialect: :openai_chat,
          engine: :ollama,
          base_url: "http://inference.internal:11434",
          auth: :none,
          models: ["ask-lan-model", "ask-multiple"],
          priority: 20
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Capability.replace_declared([])

      for key <- ~w(ask.enabled ask.model ask.mode ask.max_cost_usd_per_question query.enabled) do
        :ets.delete(SettingsCache.table(), key)
      end
    end)

    :ok
  end

  defp put!(key, value), do: {:ok, _} = Settings.put(key, value, nil, "test")

  defp mint_ask_key! do
    {:ok, key, _token} =
      Keys.create_key(%{name: "ask-cfg-#{System.unique_integer([:positive])}", role: "ask"})

    on_exit(fn -> Keys.revoke_key(key.name) end)
    key
  end

  @tag :tmp_dir
  test "evaluation refuses unknown selections and reports a broken question without asking a model",
       %{tmp_dir: dir} do
    import ExUnit.CaptureIO
    alias Mix.Tasks.Ixway.Ask.Eval
    oban = Application.fetch_env!(:ixway, Oban)
    on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)

    assert capture_io(:stderr, fn ->
             assert catch_exit(Eval.run([])) == {:shutdown, 1}
           end) =~ "ask.enabled"

    mint_ask_key!()
    put!("ask.enabled", true)
    put!("ask.model", "ask-local-model")
    put!("ask.mode", "single_query")
    path = Path.join(dir, "questions.exs")

    File.write!(path, """
    [%{name: "missing-entity", question: "Which project?",
       spec: %{"from" => "no-such-entity", "aggregate" => [%{"count" => true}]},
       facts: fn _ -> [] end}]
    """)

    args = ["--questions", path]

    for {flags, reason} <- [
          {~w(--mode unsupported), "unknown --mode"},
          {~w(--only unknown), "no question named"},
          {~w(--model no-such-model), "no-such-model"}
        ] do
      assert capture_io(:stderr, fn ->
               assert catch_exit(Eval.run(args ++ flags)) == {:shutdown, 1}
             end) =~ reason
    end

    table = capture_io(fn -> Eval.run(args ++ ~w(--only missing-entity)) end)
    assert table =~ "ground_truth_failed"
    assert table =~ "0/1 grounded"
    assert table =~ "0/0 facts"

    markdown =
      capture_io(fn ->
        Eval.run(args ++ ~w(--mode single_query --model ask-local-model --markdown))
      end)

    assert markdown =~ "| `missing-entity` | ground_truth_failed | ok | 0/0 | 0 | 0 |"
    assert markdown =~ "0/1 grounded"
  end

  test "off by default, with the switch named" do
    assert Config.resolve() == {:off, :disabled}
    assert Config.reason_text(:disabled) =~ "ask.enabled"
  end

  test "on without a model resolves off with the model named" do
    put!("ask.enabled", true)
    assert Config.resolve() == {:off, :no_model}
    assert Config.consent() =~ "No model is set"
  end

  test "on with a model but no ask key resolves off and names the mint command" do
    put!("ask.enabled", true)
    put!("ask.model", "ask-remote-model")
    assert Config.resolve() == {:off, :no_key}
    assert Config.reason_text(:no_key) =~ "--role ask"
  end

  test "prerequisites answer every half at once, where resolve stops at the first" do
    assert Config.resolve() == {:off, :disabled}

    assert [
             %{id: :enabled, met?: false},
             %{id: :query, met?: true},
             %{id: :model, met?: false, model: nil},
             %{id: :key, met?: false},
             %{id: :route, met?: false, model: nil, backend_id: nil}
           ] = Config.prerequisites()

    put!("ask.model", "ask-remote-model")
    mint_ask_key!()

    # Still off at the switch, but everything behind it reads done.
    assert Config.resolve() == {:off, :disabled}

    assert [
             %{id: :enabled, met?: false},
             %{id: :query, met?: true},
             %{id: :model, met?: true, model: "ask-remote-model"},
             %{id: :key, met?: true},
             %{id: :route, met?: true, backend_id: "ask-remote"}
           ] = Config.prerequisites()
  end

  test "disabling queries keeps a fully configured Ask off at resolution" do
    put!("ask.enabled", true)
    put!("ask.model", "ask-remote-model")
    mint_ask_key!()
    put!("query.enabled", false)
    assert {:off, :query_disabled} = Config.resolve()
    assert Config.reason_text(:query_disabled) =~ "query.enabled"
    assert %{id: :query, met?: false} in Config.prerequisites()
  end

  test "on with a model nothing routes resolves off with the model named" do
    put!("ask.enabled", true)
    put!("ask.model", "nobody-serves-this")
    mint_ask_key!()

    assert Config.resolve() == {:off, {:no_route, "nobody-serves-this"}}
    assert Config.consent() =~ "No configured backend serves nobody-serves-this"
  end

  test "fully configured resolves the backend the router would pick, and the limits" do
    put!("ask.enabled", true)
    put!("ask.model", "ask-remote-model")
    put!("ask.max_cost_usd_per_question", 0.5)
    key = mint_ask_key!()

    assert {:ok, resolved} = Config.resolve()
    assert resolved.model == "ask-remote-model"
    assert resolved.backend_id == "ask-remote"
    assert resolved.remote? == true
    assert resolved.key.id == key.id
    assert resolved.mode == :auto

    assert resolved.limits == %{
             max_cost_usd: 0.5,
             max_tool_calls: 8,
             max_iterations: 12,
             result_row_cap: 200
           }
  end

  test "a backend whose descriptor states no tool calling resolves off in tools mode, and says why" do
    put!("ask.enabled", true)
    put!("ask.model", "ask-remote-model")
    put!("ask.mode", "tools")
    mint_ask_key!()

    assert {:ok, _resolved} = Config.resolve()

    # Silence is not a refusal, but a descriptor that names what the backend
    # can do and omits tools is: the loop would only ever answer ungrounded.
    Capability.replace_declared([
      %{backend: "ask-remote", model: "ask-remote-model", capabilities: [:completion]}
    ])

    assert Config.resolve() == {:off, {:no_tools, "ask-remote"}}

    assert %{met?: false, backend_id: "ask-remote"} =
             Enum.find(Config.prerequisites(), &(&1.id == :tools))

    assert Config.reason_text({:no_tools, "ask-remote"}) =~ "no tool calling"
    assert Config.reason_text({:no_tools, "ask-remote"}) =~ "mix ixway.probe_capabilities"

    Capability.replace_declared([
      %{backend: "ask-remote", model: "ask-remote-model", capabilities: [:completion, :tools]}
    ])

    assert {:ok, _again} = Config.resolve()
  end

  test "a backend without tools is still on under auto and single_query, which have a rung for it" do
    put!("ask.enabled", true)
    put!("ask.model", "ask-remote-model")
    mint_ask_key!()

    Capability.replace_declared([
      %{backend: "ask-remote", model: "ask-remote-model", capabilities: [:completion]}
    ])

    put!("ask.mode", "tools")
    assert Config.resolve() == {:off, {:no_tools, "ask-remote"}}

    put!("ask.mode", "auto")
    assert {:ok, %{mode: :auto}} = Config.resolve()

    put!("ask.mode", "single_query")
    assert {:ok, %{mode: :single_query}} = Config.resolve()
  end

  test "the consent copy names the mode, and an unusable mode value falls to auto" do
    put!("ask.model", "ask-remote-model")

    assert Config.mode() == :auto
    assert Config.consent() =~ "Mode auto"
    assert Config.consent() =~ "falling through to a single validated query"

    put!("ask.mode", "tools")
    assert Config.mode() == :tools
    assert Config.consent() =~ "Mode tools"
    assert Config.consent() =~ "answers ungrounded rather than answering"

    put!("ask.mode", "single_query")
    assert Config.mode() == :single_query
    assert Config.consent() =~ "Mode single_query"
    assert Config.consent() =~ "the model writes no answer prose"
  end

  test "the mode is named even when no model is set, so the toggle copy is never silent about it" do
    assert Config.consent() =~ "No model is set"
    assert Config.consent() =~ "Mode auto"
  end

  test "the consent copy says remote for a cloud backend and local for an engine" do
    put!("ask.model", "ask-remote-model")
    assert Config.consent() =~ "on backend ask-remote, which is remote"

    put!("ask.model", "ask-local-model")
    assert Config.consent() =~ "on backend ask-local, which is on this node’s loopback (ollama)"
    assert Config.consent() =~ "never sent"
  end

  test "opening Ask and its consent never invokes a request-time ranking strategy" do
    intent = %Intent{
      name: "ask-inline-profile",
      targets: [%{backend: "ask-remote", model: "ask-remote-model"}],
      strategy: {RequestOnlyStrategy, [test: self()]},
      capability: :standard
    }

    put!("ask.enabled", true)
    put!("ask.model", intent.name)
    mint_ask_key!()
    :ok = Registry.put_intent(intent)
    Capability.put("ask-remote", "ask-remote-model", [:completion], :declared, :standard)
    assert {:ok, %{backend_id: "ask-remote"}} = Config.resolve()
    assert Config.consent() =~ "ask-remote"
    refute_receive :billed_request, 0
  end

  test "self-hosted network inference and routes with possible fallback disclose where data may go" do
    put!("ask.enabled", true)
    mint_ask_key!()
    put!("ask.model", "ask-lan-model")
    assert {:ok, %{remote?: true}} = Config.resolve()
    assert Config.consent() =~ "a self-hosted network endpoint (ollama)"
    refute Config.content_consent() =~ "this node’s loopback"

    put!("ask.model", "ask-multiple")

    for copy <- [Config.consent(), Config.content_consent()] do
      assert copy =~ "self-hosted network endpoint"
      assert copy =~ "remote"
      assert copy =~ "this node’s loopback"
    end
  end
end
