defmodule Mix.Tasks.Ixway.Switchyard.RoutesTest do
  # Writes `Ixway.Gateway.Capability`'s node-global ETS table
  # (`load_declared_capabilities/1` calls `replace_declared/1`), same as
  # `Ixway.Gateway.CapabilityTest`'s own writers — async: false so nothing
  # overlaps that suite's `async: true` reads.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Ixway.Gateway.Capability
  alias Ixway.Gateway.Routing.External
  alias Ixway.Operator.SettingsCache
  alias Mix.Tasks.Ixway.Switchyard.Routes

  @anthropic %{
    id: "cloud-anthropic",
    dialect: :anthropic,
    base_url: "https://api.anthropic.com",
    models: ["claude-opus-4-1", "claude-haiku-4-5"]
  }

  @ollama %{
    id: "local-ollama",
    dialect: :openai_chat,
    base_url: "http://localhost:11434/v1",
    models: ["qwen3-coder:30b"]
  }

  @declared_capabilities [
    %{
      backend: "local-ollama",
      model: "qwen3-coder:30b",
      class: :standard,
      capabilities: [:completion, :tools]
    },
    %{
      backend: "cloud-anthropic",
      model: "claude-opus-4-1",
      class: :frontier,
      capabilities: [:completion, :tools]
    },
    %{
      backend: "cloud-anthropic",
      model: "claude-haiku-4-5",
      class: :standard,
      capabilities: [:completion, :tools]
    }
  ]

  @two_target_intent %{
    name: "ixway/auto",
    capability: :standard,
    targets: [
      %{backend: "local-ollama", model: "qwen3-coder:30b"},
      %{backend: "cloud-anthropic", model: "claude-opus-4-1"}
    ],
    strategy: {External, [route_id: "ixway-auto", capable: :frontier, efficient: :standard]},
    mode: :shadow,
    pin: false
  }

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway, [])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Capability.reset()
    end)

    :ok
  end

  defp configure(overrides) do
    config =
      Keyword.merge(
        [backends: [@anthropic, @ollama], declared_capabilities: @declared_capabilities],
        overrides
      )

    Application.put_env(:ixway, Ixway.Gateway, config)
  end

  test "Responses clients receive the API base including the configured prefix" do
    responses =
      Map.merge(@ollama, %{
        dialect: :responses,
        base_url: "http://localhost:11434",
        api_prefix: "/compat"
      })

    configure(backends: [@anthropic, responses], intents: [@two_target_intent])
    assert {:ok, doc} = Toml.decode(capture_io(fn -> Routes.run(["--dry-run"]) end))

    assert doc["llm_clients"]["local-ollama"] == %{
             "format" => "openai_responses",
             "base_url" => "http://localhost:11434/compat"
           }
  end

  test "a two-target External intent generates valid TOML with no api_key_env anywhere" do
    configure(intents: [@two_target_intent])

    toml = capture_io(fn -> Routes.run(["--dry-run"]) end)

    refute toml =~ "api_key_env"

    assert {:ok, doc} = Toml.decode(toml)
    assert doc["schema_version"] == 1

    assert doc["llm_clients"]["cloud-anthropic"] == %{
             "format" => "anthropic_messages",
             "base_url" => "https://api.anthropic.com"
           }

    assert doc["llm_clients"]["local-ollama"] == %{
             "format" => "openai_chat",
             "base_url" => "http://localhost:11434/v1"
           }

    route = doc["routes"]["ixway_auto"]
    assert route["id"] == "ixway-auto"
    assert route["type"] == "stage_router"
    assert route["capable_target"] == "cloud-anthropic__claude-opus-4-1"
    assert route["efficient_target"] == "local-ollama__qwen3-coder_30b"
    assert route["picker"] == "efficient_first"
    assert route["confidence_threshold"] == 0.5

    assert doc["targets"]["cloud-anthropic__claude-opus-4-1"] == %{
             "id" => "cloud-anthropic/claude-opus-4-1",
             "llm_client" => "cloud-anthropic"
           }
  end

  test "a missing route_id errors naming the intent" do
    intent = %{
      @two_target_intent
      | strategy: {External, [capable: :frontier, efficient: :standard]}
    }

    configure(intents: [intent])

    assert_raise Mix.Error, ~r/ixway\/auto.*route_id/, fn ->
      capture_io(fn -> Routes.run(["--dry-run"]) end)
    end
  end

  test "an intent with no candidate in the required class errors" do
    intent = %{
      @two_target_intent
      | targets: [%{backend: "local-ollama", model: "qwen3-coder:30b"}],
        strategy: {External, [route_id: "ixway-auto", capable: :frontier, efficient: :standard]}
    }

    configure(intents: [intent])

    assert_raise Mix.Error, ~r/ixway\/auto.*:frontier/, fn ->
      capture_io(fn -> Routes.run(["--dry-run"]) end)
    end
  end

  test "two intents sharing one backend emit exactly one llm_clients block for it" do
    second_intent = %{
      @two_target_intent
      | name: "ixway/second",
        targets: [
          %{backend: "cloud-anthropic", model: "claude-opus-4-1"},
          %{backend: "cloud-anthropic", model: "claude-haiku-4-5"}
        ],
        strategy: {External, [route_id: "ixway-second", capable: :frontier, efficient: :standard]}
    }

    configure(intents: [@two_target_intent, second_intent])

    toml = capture_io(fn -> Routes.run(["--dry-run"]) end)

    assert {:ok, doc} = Toml.decode(toml)
    assert map_size(doc["llm_clients"]) == 2
    assert Enum.count(:binary.matches(toml, "[llm_clients.")) == 2
  end

  test "--dry-run prints without writing a file" do
    configure(intents: [@two_target_intent])

    out_dir =
      Path.join(System.tmp_dir!(), "switchyard-routes-test-#{System.unique_integer([:positive])}")

    out_path = Path.join(out_dir, "routes.toml")
    on_exit(fn -> File.rm_rf!(out_dir) end)

    toml = capture_io(fn -> Routes.run(["--dry-run", "--out", out_path]) end)

    assert toml =~ "schema_version = 1"
    refute File.exists?(out_path)
  end

  test "uses the effective stored topology and leaves dry-run stdout as TOML" do
    configure(intents: [])
    previous = :ets.lookup(SettingsCache.table(), "gateway.topology")

    :ets.insert(SettingsCache.table(), {"gateway.topology", %{"value" => stored_topology()}})

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Enum.each(previous, &:ets.insert(SettingsCache.table(), &1))
    end)

    toml = capture_io(fn -> Routes.run(["--dry-run"]) end)

    assert {:ok, %{"routes" => %{"ixway_auto" => route}}} = Toml.decode(toml)
    assert route["id"] == "stored-auto"

    diagnostics = capture_io(:stderr, fn -> Routes.run(["--dry-run"]) end)
    assert diagnostics =~ "topology source=store"
    assert diagnostics =~ ~r/revision=[0-9a-f]{64}/
  end

  test "more than one candidate in a class warns and keeps only the first" do
    intent = %{
      @two_target_intent
      | targets: [
          %{backend: "local-ollama", model: "qwen3-coder:30b"},
          %{backend: "cloud-anthropic", model: "claude-haiku-4-5"},
          %{backend: "cloud-anthropic", model: "claude-opus-4-1"}
        ]
    }

    configure(intents: [intent])

    output = capture_io(fn -> Routes.run(["--dry-run"]) end)
    warning = capture_io(:stderr, fn -> Routes.run(["--dry-run"]) end)

    assert warning =~ "left out of Switchyard's view"
    assert warning =~ "cloud-anthropic/claude-haiku-4-5"

    assert {:ok, doc} = Toml.decode(output)
    assert doc["routes"]["ixway_auto"]["efficient_target"] == "local-ollama__qwen3-coder_30b"
  end

  defp stored_topology do
    %{
      "backends" => [
        %{
          "id" => "stored-anthropic",
          "dialect" => "anthropic",
          "base_url" => "https://stored.example.test",
          "models" => ["stored-opus"]
        },
        %{
          "id" => "stored-local",
          "dialect" => "openai_chat",
          "base_url" => "http://stored.example.test/v1",
          "models" => ["stored-qwen"]
        }
      ],
      "declared_capabilities" => [
        %{
          "backend" => "stored-anthropic",
          "model" => "stored-opus",
          "class" => "frontier",
          "capabilities" => ["completion"]
        },
        %{
          "backend" => "stored-local",
          "model" => "stored-qwen",
          "class" => "standard",
          "capabilities" => ["completion"]
        }
      ],
      "intents" => [
        %{
          "name" => "ixway/auto",
          "capability" => "standard",
          "targets" => [
            %{"backend" => "stored-local", "model" => "stored-qwen"},
            %{"backend" => "stored-anthropic", "model" => "stored-opus"}
          ],
          "strategy" => %{
            "module" => "Ixway.Gateway.Routing.External",
            "opts" => %{
              "route_id" => "stored-auto",
              "call" => "inline",
              "capable" => "frontier",
              "efficient" => "standard"
            }
          }
        }
      ]
    }
  end
end
