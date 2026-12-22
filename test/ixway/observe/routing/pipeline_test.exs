defmodule Ixway.Observe.Routing.PipelineTest do
  @moduledoc """
  What a routing profile did, read back from recorded decisions (ADR-0249
  decision 2): arrived, named by, excluded, decided or declined with the
  reason, floor reinstated, pinned, and dispatched per model. An Enforced
  profile that declines most of its requests is flagged.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Observe.Routing.Pipeline
  alias Ixway.RoutingDecisionFixtures, as: Fixtures

  @system_one "Ixway.Gateway.Routing.SystemOne"
  @stage "Ixway.Gateway.Routing.Stage"
  @opus %{"backend" => "cloud", "model" => "opus"}
  @sonnet %{"backend" => "cloud", "model" => "sonnet"}

  setup do
    %{key: Fixtures.key(), name: "ixway/pipe-#{System.unique_integer([:positive])}"}
  end

  test "counts each step of a profile's recorded requests", %{key: key, name: name} do
    decided = %{
      "intent" => name,
      "reason" => "strategy",
      "strategy" => Fixtures.strategy(@stage, "enforce"),
      "selected" => @opus,
      "resolved_via" => "key_default_intent"
    }

    Fixtures.seed(key, decided)
    Fixtures.seed(key, %{decided | "resolved_via" => "intent"})

    Fixtures.seed(
      key,
      Map.merge(decided, %{
        "strategy" => Fixtures.strategy(@stage, "enforce", "declined"),
        "selected" => @sonnet,
        "excluded" => [%{"target" => @opus, "reason" => "cooldown"}],
        "constraints" => %{"floor_reinstated" => "declined"},
        "attempts" => [%{}, %{}]
      })
    )

    Fixtures.seed(key, %{
      decided
      | "strategy" => Fixtures.strategy(@stage, "enforce", "tier_unavailable"),
        "reason" => "session_pin",
        "selected" => @sonnet
    })

    # Another profile's request, and one outside the window.
    Fixtures.seed(key, %{decided | "intent" => "ixway/other"})
    Fixtures.seed(key, decided, 8 * 86_400)

    summary = Pipeline.profile(name)

    assert summary.requests == 4
    assert summary.named_by == [{"key_default_intent", 3}, {"intent", 1}]
    assert summary.excluded == %{requests: 1, reasons: [{"cooldown", 1}]}

    assert summary.strategy == %{
             ranked: 4,
             enforced: 4,
             decided: 2,
             declined: 1,
             fell_back: [{"tier_unavailable", 1}],
             agreed: 4
           }

    assert summary.floor_reinstated == 1
    assert summary.pinned == 1
    assert summary.failover == 1

    assert summary.dispatched == [{@sonnet, 2}, {@opus, 2}] or
             summary.dispatched == [{@opus, 2}, {@sonnet, 2}]

    refute Pipeline.declining?(summary)
  end

  test "an Enforced profile that decided none of its requests is flagged", %{key: key, name: name} do
    for _ <- 1..12 do
      Fixtures.seed(key, %{
        "intent" => name,
        "reason" => "strategy",
        "strategy" => Fixtures.strategy(@system_one, "enforce", "none")
      })
    end

    summary = Pipeline.profile(name)
    assert summary.strategy.decided == 0
    assert summary.strategy.fell_back == [{"none", 12}]
    assert Pipeline.declining?(summary)

    assert %{requests: 12, decided: 0, fallback: "none"} = summary.enforced
  end

  test "a Shadow profile is never flagged, and a handful of requests is too few to judge", %{
    key: key,
    name: name
  } do
    for _ <- 1..12 do
      Fixtures.seed(key, %{
        "intent" => name,
        "strategy" => Fixtures.strategy(@system_one, "shadow", "none")
      })
    end

    refute Pipeline.declining?(Pipeline.profile(name))

    other = name <> "-few"

    for _ <- 1..3 do
      Fixtures.seed(key, %{
        "intent" => other,
        "strategy" => Fixtures.strategy(@system_one, "enforce", "none")
      })
    end

    refute Pipeline.declining?(Pipeline.profile(other))
  end

  test "a profile with no recorded requests reads as empty", %{name: name} do
    assert %{requests: 0, named_by: [], dispatched: []} = Pipeline.profile(name)
    refute Pipeline.declining?(Pipeline.profile(name))
  end
end
