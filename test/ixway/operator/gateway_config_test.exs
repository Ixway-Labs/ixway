defmodule Ixway.Operator.GatewayConfigTest do
  @moduledoc """
  The two halves of ADR-0081's topology surface: what `/settings` renders and
  what a store-managed deployment can actually persist.

  Both were silently broken. An intent declaring a strategy made `editable/0`
  return a `{module, opts}` tuple, which took the settings page down with a
  `Protocol.UndefinedError` the moment it reached `Jason.encode!/1`; and
  `intent!/1` read seven keys and dropped the three ADR-0081 added, so a
  document saying `"mode": "enforce"` persisted, rendered back, and shadowed.
  """

  # Reads and writes the application-level gateway topology.
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.{Classifier, External, Stage}
  alias Ixway.Operator.GatewayConfig

  @stage_opts [capable: :frontier, efficient: :standard, recent_window: 4]

  setup do
    original = Application.fetch_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end
    end)

    :ok
  end

  describe "the savings baseline" do
    @baseline_backend %{
      "id" => "cloud",
      "provider" => "anthropic",
      "models" => [],
      "auth" => "client_passthrough"
    }

    test "names a provider, which round-trips onto the runtime baseline" do
      document = %{
        "backends" => [@baseline_backend],
        "baseline" => %{"model" => "claude-sonnet-5-5", "backend" => "cloud", "ref" => "MSA-1"}
      }

      assert {:ok, canonical} = GatewayConfig.validate(document)
      assert canonical["baseline"]["backend"] == "cloud"
      assert GatewayConfig.to_runtime!(canonical)[:baseline].backend == "cloud"
    end

    test "a provider that is not a configured backend is refused" do
      assert {:error, message} =
               GatewayConfig.validate(%{
                 "backends" => [@baseline_backend],
                 "baseline" => %{"model" => "claude-sonnet-5-5", "backend" => "absent"}
               })

      assert message =~ "baseline backend"
    end
  end

  describe "imported model card snapshots" do
    @card %{
      "description" => "Catalog capability description.",
      "evidence_ref" => "llmdb:nvidia:vendor/model",
      "revision" => "sha256:abc"
    }
    @card_backend %{
      "id" => "cloud",
      "provider" => "nvidia",
      "models" => [],
      "auth" => "client_passthrough"
    }

    test "description provenance and an explicit removal survive topology roundtrips without capabilities" do
      for card <- [@card, nil] do
        document = %{
          "backends" => [@card_backend],
          "model_cards" => [%{"backend" => "cloud", "model" => "vendor/model", "card" => card}]
        }

        assert {:ok, canonical} = GatewayConfig.validate(document)
        assert hd(canonical["model_cards"])["card"] == card
        assert canonical["declared_capabilities"] == []
        assert hd(canonical["backends"])["models"] == []
        runtime = GatewayConfig.to_runtime!(canonical)
        assert hd(runtime[:model_cards]).card == card
        assert {:ok, ^canonical} = GatewayConfig.validate(canonical)
      end
    end

    test "unknown, incomplete and oversized card data is rejected rather than discarded" do
      for card <- [
            Map.put(@card, "quality", "frontier"),
            Map.delete(@card, "revision"),
            Map.put(@card, "description", String.duplicate("x", 2_001))
          ] do
        assert {:error, _} =
                 GatewayConfig.validate(%{
                   "backends" => [@card_backend],
                   "model_cards" => [
                     %{"backend" => "cloud", "model" => "vendor/model", "card" => card}
                   ]
                 })
      end
    end

    test "inventory rejects duplicate identities, unknown backends and unknown entry fields" do
      row = %{"backend" => "cloud", "model" => "vendor/model", "card" => @card}

      for cards <- [
            [row, row],
            [Map.put(row, "backend", "absent")],
            [Map.put(row, "capabilities", ["tools"])],
            [Map.delete(row, "card")]
          ] do
        assert {:error, _} =
                 GatewayConfig.validate(%{"backends" => [@card_backend], "model_cards" => cards})
      end
    end
  end

  describe "encoding a declared strategy" do
    test "an intent with a strategy still renders as JSON, and names the module" do
      configure_intent(strategy: {Stage, @stage_opts})

      # `IxwayWeb.Live.SettingsLive` does exactly this to fill the topology
      # textarea, so a term Jason refuses here is a 500 on /settings.
      assert {:ok, json} = GatewayConfig.editable() |> Jason.encode()

      assert %{"intents" => [%{"strategy" => strategy}]} = Jason.decode!(json)

      assert %{"module" => "Ixway.Gateway.Routing.Stage", "opts" => opts} = strategy

      assert opts == %{
               "capable" => "frontier",
               "efficient" => "standard",
               "recent_window" => 4
             }
    end

    test "an intent that declares no strategy is untouched by the projection" do
      configure_intent([])

      assert %{"intents" => [intent]} = GatewayConfig.editable()
      refute Map.has_key?(intent, "strategy")
      assert intent["targets"] == [%{"backend" => "local", "model" => "qwen3-coder:30b"}]
    end

    test "what the page renders is what the document parser reads back" do
      configure_intent(strategy: {Stage, @stage_opts}, mode: :enforce, pin: false)

      document = GatewayConfig.editable() |> Jason.encode!() |> Jason.decode!()

      assert [intent] = GatewayConfig.to_runtime!(document)[:intents]
      assert {Stage, opts} = intent.strategy
      assert Enum.sort(opts) == Enum.sort(@stage_opts)
      assert intent.mode == :enforce
      assert intent.pin == false

      # And the round trip lands on something the intent constructor accepts,
      # which is the only thing that makes it a round trip rather than a
      # shape that merely parses.
      assert %Intent{strategy: {Stage, _opts}, mode: :enforce, pin: false} =
               Intent.from_config!(intent)
    end
  end

  describe "the stored intent's routing fields" do
    test "mode, pin and strategy are carried onto the runtime intent" do
      [intent] =
        intents(%{
          "mode" => "enforce",
          "pin" => false,
          "strategy" => %{
            "module" => "Ixway.Gateway.Routing.Stage",
            "opts" => %{"capable" => "frontier", "confidence_threshold" => 0.75}
          }
        })

      assert intent.mode == :enforce
      assert intent.pin == false
      assert {Stage, opts} = intent.strategy
      assert opts[:capable] == :frontier
      assert opts[:confidence_threshold] == 0.75
    end

    test "an intent stating none of the three gets ADR-0081's defaults" do
      assert [%{mode: :shadow, pin: true, strategy: nil}] = intents(%{})
    end

    test "a mode that is not one is refused rather than dropped" do
      assert_raise ArgumentError, ~r/intent mode/, fn -> intents(%{"mode" => "enforcing"}) end
    end

    test "a pin that is not a boolean is refused" do
      assert_raise ArgumentError, ~r/boolean/, fn -> intents(%{"pin" => "false"}) end
    end

    test "an unknown key inside an intent is refused, like an unknown top-level one" do
      assert_raise ArgumentError, ~r/unknown intent fields: enforce/, fn ->
        intents(%{"enforce" => true})
      end
    end

    test "stored strategy call and picker enums decode to their closed runtime vocabulary" do
      for {call, expected} <- [{"advisory", :advisory}, {"inline", :inline}] do
        assert [external] =
                 intents(%{
                   "strategy" => %{
                     "module" => "Ixway.Gateway.Routing.External",
                     "opts" => %{
                       "route_id" => "switchyard/auto",
                       "call" => call,
                       "capable" => "frontier",
                       "efficient" => "standard"
                     }
                   }
                 })

        assert {External, external_opts} = external.strategy
        assert external_opts[:call] == expected
        assert external_opts[:capable] == :frontier
        assert external_opts[:efficient] == :standard
        assert %Intent{} = Intent.from_config!(external)
      end

      assert [stage] =
               intents(%{
                 "strategy" => %{
                   "module" => "Ixway.Gateway.Routing.Stage",
                   "opts" => %{"picker" => "capable_first"}
                 }
               })

      assert {Stage, stage_opts} = stage.strategy
      assert stage_opts[:picker] == :capable_first
      assert %Intent{} = Intent.from_config!(stage)
    end

    test "stored classifier call modes decode without creating atoms" do
      for {call, expected} <- [{"deferred", :deferred}, {"off", :off}] do
        assert [intent] = intents(%{"strategy" => classifier_strategy(call)})
        assert {Classifier, opts} = intent.strategy
        assert opts[:call] == expected
        assert %Intent{} = Intent.from_config!(intent)
      end
    end

    @tag :on_path_classifier
    test "the stored blocking classifier call reaches the strategy validator" do
      original = System.get_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH")
      System.put_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH", "true")

      on_exit(fn ->
        if original do
          System.put_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH", original)
        else
          System.delete_env("IXWAY_ROUTING_CLASSIFIER_ON_PATH")
        end
      end)

      assert [intent] = intents(%{"strategy" => classifier_strategy("blocking")})
      assert {Classifier, opts} = intent.strategy
      assert opts[:call] == :blocking
      assert %Intent{} = Intent.from_config!(intent)
    end

    test "a strategy client module round-trips through the stored document" do
      configure_intent(
        strategy: {External, [route_id: "switchyard/auto", client: External.Client.HTTP]}
      )

      document = GatewayConfig.editable() |> Jason.encode!() |> Jason.decode!()
      assert [intent] = GatewayConfig.to_runtime!(document)[:intents]
      assert {External, opts} = intent.strategy
      assert opts[:client] == External.Client.HTTP
      assert %Intent{} = Intent.from_config!(intent)
    end
  end

  describe "the requested tier reaches the document (ADR-0090 decision 5)" do
    test "an intent stating none gets ADR-0088's floor" do
      assert [%{requested_tier: :floor}] = intents(%{})
    end

    test "hint with enforce round-trips through decode and encode" do
      assert [intent] = intents(%{"requested_tier" => "hint", "mode" => "enforce"})
      assert intent.requested_tier == :hint

      # And back out to the document `/settings` renders and an operator saves.
      configure_intent(requested_tier: :hint, mode: :enforce)
      assert %{"intents" => [rendered]} = GatewayConfig.editable()
      assert rendered["requested_tier"] == "hint"

      assert [%{requested_tier: :hint}] =
               GatewayConfig.to_runtime!(%{"intents" => [rendered]})[:intents]
    end

    test "hint with shadow is refused with the file's own message" do
      # The point of decision 5: one check, reached from both places. A
      # document that could save what `config/config.exs` refuses is a lever
      # whose two halves disagree.
      file =
        assert_raise ArgumentError, fn ->
          Intent.from_config!(%{
            name: "ixway/auto",
            capability: :standard,
            targets: [%{backend: "local", model: "qwen3-coder:30b"}],
            requested_tier: :hint
          })
        end

      document =
        assert_raise ArgumentError, fn -> intents(%{"requested_tier" => "hint"}) end

      assert document.message == file.message
      assert document.message =~ "requested_tier :hint requires mode :enforce"
    end

    test "a tier that is not one is refused rather than dropped" do
      assert_raise ArgumentError, ~r/unknown requested_tier/, fn ->
        intents(%{"requested_tier" => "suggestion"})
      end
    end

    test "the document accepts exactly the intent struct's fields" do
      # ADR-0090 decision 5's whole point: `requested_tier` shipped on the
      # struct and not on the document, and nothing said so. The next field
      # fails here instead.
      struct_fields =
        %Intent{name: "ixway/auto", capability: :standard, targets: []}
        |> Map.from_struct()
        |> Map.keys()
        |> MapSet.new(&Atom.to_string/1)

      assert MapSet.new(GatewayConfig.intent_fields()) == struct_fields
    end
  end

  describe "resolving the strategy module" do
    test "a module this release does not carry is a config error, not a request-time surprise" do
      assert_raise ArgumentError, ~r/unknown strategy module/, fn ->
        intents(%{"strategy" => %{"module" => "Ixway.Gateway.Routing.Imaginary"}})
      end
    end

    test "a module that exists but cannot rank is refused too" do
      assert_raise ArgumentError, ~r/does not export rank\/3/, fn ->
        intents(%{"strategy" => %{"module" => "Ixway.Gateway.Registry"}})
      end
    end

    test "a strategy that is not an object, and an unknown field inside one, are refused" do
      assert_raise ArgumentError, ~r/strategy must be an object/, fn ->
        intents(%{"strategy" => "Ixway.Gateway.Routing.Stage"})
      end

      assert_raise ArgumentError, ~r/unknown strategy fields: version/, fn ->
        intents(%{
          "strategy" => %{"module" => "Ixway.Gateway.Routing.Stage", "version" => 2}
        })
      end
    end

    test "an option name nothing in the release uses never becomes an atom" do
      assert_raise ArgumentError, ~r/unknown strategy option/, fn ->
        intents(%{
          "strategy" => %{
            "module" => "Ixway.Gateway.Routing.Stage",
            "opts" => %{"quite_definitely_not_an_option" => 1}
          }
        })
      end
    end

    test "an option value that is neither a scalar nor a class is refused" do
      assert_raise ArgumentError, ~r/strategy option "capable"/, fn ->
        intents(%{
          "strategy" => %{
            "module" => "Ixway.Gateway.Routing.Stage",
            "opts" => %{"capable" => ["frontier"]}
          }
        })
      end
    end
  end

  defp configure_intent(fields) do
    intent =
      Map.merge(
        %{
          name: "ixway/auto",
          capability: :standard,
          targets: [%{backend: "local", model: "qwen3-coder:30b"}]
        },
        Map.new(fields)
      )

    Application.put_env(:ixway, Ixway.Gateway, intents: [intent])
  end

  defp classifier_strategy(call) do
    %{
      "module" => "Ixway.Gateway.Routing.Classifier",
      "opts" => %{
        "model" => "judge-model",
        "prompt_file" => Path.expand("priv/routing/classifier/prompt.md"),
        "card_file" => Path.expand("priv/routing/classifier/card.md"),
        "call" => call,
        "capable" => "frontier",
        "efficient" => "standard"
      }
    }
  end

  # One persisted intent document, through the parser that reads a stored
  # topology back into the runtime contract.
  defp intents(overrides) do
    document = %{
      "intents" => [
        Map.merge(
          %{
            "name" => "ixway/auto",
            "capability" => "standard",
            "targets" => [%{"backend" => "local", "model" => "qwen3-coder:30b"}]
          },
          overrides
        )
      ]
    }

    GatewayConfig.to_runtime!(document)[:intents]
  end
end
