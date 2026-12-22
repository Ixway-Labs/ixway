defmodule Ixway.Observe.Routing.PipelineTasksTest do
  @moduledoc """
  A Task intent profile's week, by lane (ADR-0288 decision 7): what each
  recorded label took and from which source, what fell back and why, and in
  which mode, read back from the decisions settlement stored.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Observe.Routing.Pipeline
  alias Ixway.RoutingDecisionFixtures, as: Fixtures

  @task_intent "Ixway.Gateway.Routing.TaskIntent"

  setup do
    %{key: Fixtures.key(), name: "ixway/tasks-#{System.unique_integer([:positive])}"}
  end

  # A decision as Task intent records it: a label and its source when a
  # lane decided, a fallback reason (and maybe a label) when it did not.
  defp decision(name, mode, features, fallback \\ nil) do
    %{
      "intent" => name,
      "reason" => if(mode == "enforce", do: "strategy", else: "declared_order"),
      "strategy" => %{
        "module" => @task_intent,
        "mode" => mode,
        "agrees" => true,
        "ranked" => [],
        "replay" => %{
          "strategy" => "task_intent",
          "version" => 1,
          "verdict" => if(fallback, do: "fallback", else: "task_lane"),
          "fallback" => fallback,
          "pin_scope" => if(fallback, do: nil, else: features["label"]),
          "feature_values" =>
            Map.merge(
              %{"label" => nil, "source" => nil, "ask_hash" => "h", "agent" => "main"},
              features
            )
        }
      }
    }
  end

  defp lane(name, mode, label, source),
    do: decision(name, mode, %{"label" => label, "source" => source})

  test "counts each lane by source, the fallbacks by reason, and the modes", %{
    key: key,
    name: name
  } do
    for _ <- 1..3, do: Fixtures.seed(key, lane(name, "shadow", "ui", "header"))
    Fixtures.seed(key, lane(name, "shadow", "ui", "judge"))
    Fixtures.seed(key, lane(name, "enforce", "ui", "carried"))
    Fixtures.seed(key, lane(name, "enforce", "review", "blocking"))
    Fixtures.seed(key, lane(name, "shadow", "subagent", "agent"))

    for _ <- 1..2, do: Fixtures.seed(key, decision(name, "shadow", %{}, "no_label"))
    Fixtures.seed(key, decision(name, "shadow", %{}, "low_confidence"))

    # A known task whose models were all filtered out fell back: it did not
    # take the lane, so it is counted with the fallbacks, not the lane.
    Fixtures.seed(
      key,
      decision(
        name,
        "enforce",
        %{"label" => "review", "source" => "header"},
        "targets_unavailable"
      )
    )

    tasks = Pipeline.tasks(name)

    assert tasks.decisions == 11
    assert tasks.modes == %{"shadow" => 8, "enforce" => 3}

    assert tasks.lanes == %{
             "ui" => %{requests: 5, sources: [{"header", 3}, {"carried", 1}, {"judge", 1}]},
             "review" => %{requests: 1, sources: [{"blocking", 1}]},
             "subagent" => %{requests: 1, sources: [{"agent", 1}]}
           }

    assert tasks.fell_back == 4

    assert tasks.fallbacks == [
             {"no_label", 2},
             {"low_confidence", 1},
             {"targets_unavailable", 1}
           ]
  end

  test "only this profile's Task intent decisions inside the window", %{key: key, name: name} do
    Fixtures.seed(key, lane(name, "shadow", "ui", "header"))
    # Just inside the window, and just outside it.
    Fixtures.seed(key, lane(name, "shadow", "ui", "judge"), 7 * 86_400 - 600)
    Fixtures.seed(key, lane(name, "shadow", "ui", "carried"), 7 * 86_400 + 600)
    # Another profile's, with the same task name.
    Fixtures.seed(key, lane("ixway/other-#{name}", "shadow", "ui", "header"))
    # This profile's name, decided by another strategy earlier in the week.
    Fixtures.seed(key, %{
      "intent" => name,
      "strategy" => Fixtures.strategy("Ixway.Gateway.Routing.Stage", "shadow")
    })

    # A request with no recorded decision strategy at all.
    Fixtures.seed(key, %{"intent" => name})

    tasks = Pipeline.tasks(name)

    assert tasks.decisions == 2
    assert tasks.lanes == %{"ui" => %{requests: 2, sources: [{"header", 1}, {"judge", 1}]}}

    since = DateTime.add(DateTime.utc_now(), -3_600, :second)
    assert Pipeline.tasks(name, since).decisions == 1
  end

  test "a window with nothing recorded says so, rather than a zero per lane", %{name: name} do
    tasks = Pipeline.tasks(name)

    assert %{decisions: 0, lanes: lanes, fell_back: 0, fallbacks: [], modes: modes} = tasks
    assert lanes == %{}
    assert modes == %{}
    assert %DateTime{} = tasks.since
  end

  test "it records counts only: no text, header value, session or key", %{key: key, name: name} do
    Fixtures.seed(
      key,
      decision(name, "shadow", %{
        "label" => "ui",
        "source" => "judge",
        "probability" => 0.97,
        "judgment_id" => "j-1",
        "ask_hash" => "secret-hash"
      })
    )

    tasks = Pipeline.tasks(name)
    printed = inspect(tasks)

    refute printed =~ "secret-hash"
    refute printed =~ "j-1"
    refute printed =~ key.id
    refute printed =~ "pipeline-"
  end
end
