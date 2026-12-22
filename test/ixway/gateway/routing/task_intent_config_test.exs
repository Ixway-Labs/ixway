defmodule Ixway.Gateway.Routing.TaskIntentConfigTest do
  @moduledoc """
  Task intent's one nested option through the stored-document decoders: the
  topology document (`GatewayConfig`) and a control-plan's
  `routing.profile.put`. Fail closed at load, no atoms from operator
  strings, and a document that round-trips.
  """

  use ExUnit.Case, async: true

  alias Ixway.Admin.Operations.RoutingProfilePut
  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.TaskIntent
  alias Ixway.Operator.GatewayConfig

  @targets [
    %{"backend" => "anthropic", "model" => "claude-std"},
    %{"backend" => "openai", "model" => "gpt-big"},
    %{"backend" => "local", "model" => "qwen"}
  ]

  @tasks [
    %{
      "name" => "architecture",
      "definition" => "Designing systems and planning large changes.",
      "targets" => [%{"backend" => "openai", "model" => "gpt-big"}]
    },
    %{
      "name" => "ui",
      "targets" => [
        %{"backend" => "local", "model" => "qwen"},
        %{"backend" => "anthropic", "model" => "claude-std"}
      ]
    },
    %{"name" => "subagent", "targets" => [%{"backend" => "local", "model" => "qwen"}]}
  ]

  defp document(opts, targets \\ @targets) do
    %{
      "intents" => [
        %{
          "name" => "ixway/tasks",
          "capability" => "standard",
          "targets" => targets,
          "mode" => "shadow",
          "strategy" => %{"module" => "Ixway.Gateway.Routing.TaskIntent", "opts" => opts}
        }
      ]
    }
  end

  defp load(document) do
    [config] = GatewayConfig.to_runtime!(document)[:intents]
    {:ok, Intent.from_config!(config)}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  test "a document's task list loads into the strategy's own shape" do
    assert {:ok, intent} =
             load(document(%{"tasks" => @tasks, "discovery" => "off", "threshold" => 0.95}))

    assert {TaskIntent, opts} = intent.strategy
    assert opts[:discovery] == "off"
    assert opts[:threshold] == 0.95

    assert [%{name: "architecture", definition: _, targets: [%{backend: "openai"}]} | _] =
             opts[:tasks]

    refute Map.has_key?(Enum.at(opts[:tasks], 1), :definition)
  end

  test "an operator's task name never becomes an atom" do
    name = "lane_#{System.unique_integer([:positive])}"
    tasks = [%{"name" => name, "targets" => [%{"backend" => "local", "model" => "qwen"}]}]

    assert {:ok, _intent} = load(document(%{"tasks" => tasks}))
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end

  test "the stored document round-trips through validation" do
    backends =
      for {id, provider, model} <- [
            {"anthropic", "anthropic", "claude-std"},
            {"openai", "openai", "gpt-big"},
            {"local", "ollama", "qwen"}
          ],
          do: %{
            "id" => id,
            "provider" => provider,
            "models" => [model],
            "auth" => "client_passthrough"
          }

    document = Map.put(document(%{"tasks" => @tasks}), "backends", backends)
    assert {:ok, topology} = GatewayConfig.validate(document)
    [intent] = topology["intents"]
    assert intent["strategy"]["opts"]["tasks"] == @tasks
    assert {:ok, _} = load(%{"intents" => [intent]})
  end

  test "refuses malformed, unbounded or out-of-pool task lists at load" do
    qwen = %{"backend" => "local", "model" => "qwen"}

    for {opts, message} <- [
          {%{"tasks" => "ui"}, "tasks must be a list"},
          {%{"tasks" => for(n <- 1..17, do: %{"name" => "t#{n}", "targets" => [qwen]})},
           "at most 16"},
          {%{"tasks" => [%{"name" => "ui", "targets" => [qwen], "weight" => 2}]},
           "unknown task fields"},
          {%{"tasks" => [%{"name" => "ui", "targets" => [Map.put(qwen, "region", "eu")]}]},
           "unknown task target fields"},
          {%{"tasks" => [%{"name" => "ui", "targets" => List.duplicate(qwen, 33)}]},
           "at most 32"},
          {%{"tasks" => ["ui"]}, "each task must be an object"},
          {%{"tasks" => [%{"name" => "other", "targets" => [qwen]}]}, "reserved"},
          {%{"tasks" => [%{"name" => "ui", "targets" => [%{"backend" => "x", "model" => "y"}]}]},
           "the profile's own models"},
          # The decoder refuses a key that is no atom; the strategy one that is.
          {%{"tasks" => @tasks, "colour" => "red"}, ~r/unknown (strategy )?option/}
        ] do
      assert {:error, error} = load(document(opts)), inspect(opts)
      assert error =~ message, "#{inspect(opts)}: #{error}"
    end
  end

  describe "routing.profile.put" do
    test "accepts tasks as a list, spelling targets as the document does" do
      assert {:ok, params} =
               RoutingProfilePut.cast(%{
                 "name" => "ixway/tasks",
                 "strategy" => "task_intent",
                 "strategy_options" => %{
                   "tasks" => [
                     %{
                       "name" => "ui",
                       "targets" => ["local/qwen", %{"backend" => "a", "model" => "b"}]
                     }
                   ],
                   "discovery" => "off"
                 }
               })

      assert params["strategy"] == "task_intent"

      assert params["strategy_options"]["tasks"] == [
               %{
                 "name" => "ui",
                 "targets" => [
                   %{"backend" => "local", "model" => "qwen"},
                   %{"backend" => "a", "model" => "b"}
                 ]
               }
             ]
    end

    test "refuses a structured value for any other option, and an unbounded list" do
      assert {:error, _} =
               RoutingProfilePut.cast(%{
                 "name" => "ixway/tasks",
                 "strategy_options" => %{"discovery" => ["off"]}
               })

      assert {:error, _} =
               RoutingProfilePut.cast(%{
                 "name" => "ixway/tasks",
                 "strategy_options" => %{"tasks" => List.duplicate(%{}, 17)}
               })

      assert {:error, _} =
               RoutingProfilePut.cast(%{
                 "name" => "ixway/tasks",
                 "strategy_options" => %{"tasks" => ["ui"]}
               })
    end
  end
end
