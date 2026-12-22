defmodule Ixway.Observe.Routing.Escalation.ConsumptionTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.Routing.Escalation.Consumption

  @now ~U[2026-09-10 12:00:00.000000Z]

  test "a missing retained source is not reported as no subsequent request" do
    assert [%{status: :source_request_unavailable}] = Consumption.run([judgment()], []).judgments
  end

  test "the report exposes and validates its independent query budget" do
    result =
      Consumption.run([%{judgment() | source: "offline"}], [], observation_query_budget: 7)

    assert result.observation_query_budget == 7
    assert result.observation_queries == 0

    assert_raise ArgumentError, ~r/observation_query_budget/, fn ->
      Consumption.run([], [], observation_query_budget: 0)
    end
  end

  test "timestamps alone never establish consumption, and overlaps are counted separately" do
    rows = [decision("overlap", -1), decision("later", 1)]
    result = Consumption.summarize(judgment(), rows)
    assert result.status == :visibility_unknown
    assert result.overlapping_requests == 1
    assert result.first_consumed_request_id == nil
    assert result.publication_latency_ms == nil
  end

  test "consumption requires the exact three identities and actual selected target" do
    wrong =
      put_in(
        decision("wrong", 1),
        [:routing_decision, "strategy", "replay", "feature_values"],
        evidence("another")
      )

    consumed = with_evidence(decision("consumed", 2))
    result = Consumption.summarize(judgment(), [wrong, consumed])
    assert result.status == :consumed
    assert result.first_consumed_request_id == "consumed"
    assert result.judgment_to_consumption_ms == 2_000

    fallback = %{consumed | backend_id: "fallback", resolved_model: "other"}
    assert Consumption.summarize(judgment(), [fallback]).status == :observed_dispatch_differs

    fallback =
      put_in(fallback, [:routing_decision, "selected"], %{
        "backend" => "fallback",
        "model" => "other"
      })

    assert Consumption.summarize(judgment(), [fallback]).status == :observed_dispatch_differs
  end

  test "pin and shadow visibility are not enforced dispatch; missing observations remain unknown" do
    visible = with_evidence(decision("visible", 1))
    pinned = put_in(visible, [:routing_decision, "reason"], "session_pin")
    shadow = put_in(visible, [:routing_decision, "strategy", "mode"], "shadow")
    assert Consumption.summarize(judgment(), [pinned]).status == :suppressed_pin
    assert Consumption.summarize(judgment(), [shadow]).status == :shadow_only
    assert Consumption.summarize(judgment(), []).status == :no_later_request
    assert Consumption.summarize(judgment(), [], truncated: true).status == :observation_limit

    assert Consumption.summarize(judgment(), [], budget_exhausted: true).status ==
             :report_observation_limit

    assert Consumption.summarize(%{judgment() | source: "offline"}, [visible]).status ==
             :offline_not_observed
  end

  defp judgment,
    do: %{
      id: "judge",
      request_id: "answer",
      generation: "generation",
      source: "live",
      verdict: "escalate",
      judged_at: @now
    }

  defp evidence(id \\ "judge"),
    do: %{"judgment_id" => id, "answer_request_id" => "answer", "generation" => "generation"}

  defp with_evidence(row),
    do: put_in(row, [:routing_decision, "strategy", "replay", "feature_values"], evidence())

  defp decision(id, seconds) do
    %{
      id: id,
      requested_at: DateTime.add(@now, seconds),
      backend_id: "cloud",
      resolved_model: "large",
      routing_decision: %{
        "reason" => "strategy",
        "selected" => %{"backend" => "cloud", "model" => "large"},
        "strategy" => %{
          "mode" => "enforce",
          "ranked" => [%{"backend" => "cloud", "model" => "large"}],
          "replay" => %{
            "strategy" => "escalation",
            "verdict" => "capable",
            "fallback" => nil,
            "feature_values" => %{}
          }
        }
      }
    }
  end
end
