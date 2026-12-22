defmodule IxwayWeb.SessionReplayTest do
  use ExUnit.Case, async: true

  alias IxwayWeb.SessionReplay

  @t0 ~U[2026-10-01 12:00:00.000000Z]
  defp at(ms), do: DateTime.add(@t0, ms, :millisecond)

  defp roster do
    [
      %{
        id: "main",
        kind: "main",
        label: "main",
        subagent_type: nil,
        model: "opus",
        depth: 0,
        parent_id: nil
      },
      %{
        id: "sub",
        kind: "subagent",
        label: "Trace the flow",
        subagent_type: "Explore",
        model: "sonnet",
        goal: "Trace the request flow end to end.",
        depth: 1,
        parent_id: "main"
      }
    ]
  end

  defp request(id, agent, from, to, overrides \\ %{}) do
    Map.merge(
      %{
        id: id,
        agent_id: agent,
        model: if(agent == "sub", do: "sonnet", else: "opus"),
        requested_at: at(from),
        completed_at: to && at(to),
        input_tokens: 100,
        output_tokens: 10
      },
      overrides
    )
  end

  defp call(agent, tool, issued, result, overrides \\ %{}) do
    Map.merge(
      %{
        id: "call-#{tool}-#{issued}",
        agent_id: agent,
        tool_name: tool,
        issued_at: issued && at(issued),
        result_at: result && at(result),
        is_error: false,
        spawned_agent_id: nil
      },
      overrides
    )
  end

  defp turn(agent, kind, from, to, overrides \\ %{}) do
    Map.merge(
      %{
        turn_id: "turn-#{from}",
        agent_id: agent,
        agent_kind: kind,
        started_at: from && at(from),
        ended_at: to && at(to),
        summary: "Read the router.",
        activity: "explore",
        billed_tokens: 500,
        calls: [],
        products: []
      },
      overrides
    )
  end

  test "times are milliseconds from the first request, and rows index into the agents and models" do
    payload =
      SessionReplay.payload(%{
        requests: [request("r2", "sub", 1500, 2000), request("r1", "main", 0, 900)],
        calls: [
          call("main", "Agent", 1000, 2500, %{spawned_agent_id: "sub"}),
          call("sub", "Bash", 1600, 1700, %{is_error: true}),
          # Never placed in time, so never sent.
          call("sub", "Read", nil, nil)
        ],
        turns: [
          turn("sub", "subagent", 1500, 2000),
          turn("sub", "subagent", 2100, 2200, %{
            activity: "converse",
            summary: "Said how it was doing."
          }),
          turn("main", "main", nil, nil)
        ],
        roster: roster(),
        now: at(9_999)
      })

    assert payload.models == ["sonnet", "opus"]

    assert payload.agents == [
             %{
               id: "main",
               cost: nil,
               unpriced: 0,
               label: "main",
               kind: "main",
               type: nil,
               model: "opus",
               goal: nil,
               goal_inferred: false,
               depth: 0,
               parent: nil
             },
             %{
               id: "sub",
               cost: nil,
               unpriced: 0,
               label: "Trace the flow",
               kind: "subagent",
               type: "Explore",
               model: "sonnet",
               goal: "Trace the request flow end to end.",
               goal_inferred: false,
               depth: 1,
               parent: 0
             }
           ]

    # No routing was passed, so neither request names a route.
    assert payload.requests == [
             [1, 1500, 2000, 100, 10, 0, nil, nil, nil, 0, 0, 0, nil, nil, nil],
             [0, 0, 900, 100, 10, 1, nil, nil, nil, 0, 0, 0, nil, nil, nil]
           ]

    assert payload.routes == []

    assert payload.calls == [
             [0, "Agent", 1000, 2500, false, 1, nil, nil, nil],
             [1, "Bash", 1600, 1700, true, nil, nil, nil, nil]
           ]

    # The second turn is a check-in (`Insights.check_in?/1`); the untimed one is absent.
    assert [
             [
               1,
               1500,
               2000,
               "Read the router.",
               "explore",
               500,
               false,
               "turn-1500",
               nil,
               nil,
               false
             ],
             [
               1,
               2100,
               2200,
               "Said how it was doing.",
               "converse",
               500,
               true,
               "turn-2100",
               nil,
               nil,
               false
             ]
           ] = payload.turns

    assert payload.span_ms == 2000
    assert payload.now_ms == nil
  end

  test "missing-label reasons and provisional status cross the socket without becoming summaries" do
    reason = "not labeled — content is unavailable for backfill"

    payload =
      SessionReplay.payload(%{
        requests: [request("r1", "main", 0, 900)],
        calls: [],
        turns: [
          turn("main", "main", 0, 900, %{summary: nil, reason: reason, provisional?: false})
        ],
        roster: roster(),
        now: at(1000)
      })

    assert [[0, 0, 900, nil, _, _, false, _, nil, ^reason, false]] = payload.turns

    observed =
      SessionReplay.payload(%{
        requests: [request("r1", "main", 0, 900)],
        calls: [],
        turns: [turn("main", "main", 0, 900, %{provisional?: true})],
        roster: roster(),
        now: at(1000)
      })

    assert [[_, _, _, "Read the router.", _, _, _, _, _, nil, true]] = observed.turns
  end

  test "a running request is sent without an end, beside the payload's now" do
    payload =
      SessionReplay.payload(%{
        requests: [
          request("r1", "main", 0, 900),
          request("r2", "main", 1000, nil, %{pending?: true})
        ],
        calls: [],
        turns: [],
        roster: roster(),
        now: at(4_000)
      })

    assert [_, [0, 1000, nil, 100, 10, 0, nil, nil | _]] = payload.requests
    assert payload.now_ms == 4_000
    assert payload.span_ms == 4_000
  end

  test "a request no agent claims is still drawn on the scrubber" do
    payload =
      SessionReplay.payload(%{
        requests: [request("r1", nil, 0, 900, %{model: nil})],
        calls: [],
        turns: [],
        roster: roster(),
        now: at(1_000)
      })

    assert [[nil, 0, 900, 100, 10, nil, nil, nil | _]] = payload.requests
  end

  test "each request points at how it was routed, and carries only the attempts that failed" do
    declared = %{
      requested: "ixway/frontier",
      intent: "ixway/frontier",
      reason: "declared_order",
      strategy: "Ixway.Gateway.Routing.Live",
      mode: "enforce",
      fallback?: false
    }

    routes = %{
      "r1" => Map.put(declared, :attempts, [["opus", "relayed", nil, nil]]),
      "r2" =>
        Map.put(declared, :attempts, [
          ["opus", "capacity", nil, "codex_account_unavailable"],
          ["sonnet", "relayed", nil, nil]
        ]),
      "r3" =>
        Map.merge(declared, %{
          reason: "strategy",
          strategy: "Ixway.Gateway.Routing.SystemOne",
          attempts: [["opus", "relayed", nil, nil]]
        })
    }

    payload =
      SessionReplay.payload(%{
        requests: [
          request("r1", "main", 0, 100),
          request("r2", "main", 200, 300, %{model: "sonnet"}),
          request("r3", "main", 400, 500),
          request("r4", "main", 600, 700)
        ],
        calls: [],
        turns: [],
        roster: roster(),
        now: at(1_000),
        routes: routes
      })

    assert payload.routes == [
             %{
               requested: "ixway/frontier",
               intent: "ixway/frontier",
               reason: "declared_order",
               strategy: "Live",
               mode: "enforce",
               fallback: false
             },
             %{
               requested: "ixway/frontier",
               intent: "ixway/frontier",
               reason: "strategy",
               strategy: "SystemOne",
               mode: "enforce",
               fallback: false
             }
           ]

    assert Enum.map(payload.requests, &Enum.slice(&1, 6, 2)) == [
             [0, nil],
             [0, [["opus", "capacity", nil, "codex_account_unavailable"]]],
             [1, nil],
             # Routed before decisions were recorded: no route, no attempts.
             [nil, nil]
           ]
  end

  test "the main agent's goal is the session's inferred purpose, and says it was inferred" do
    payload =
      SessionReplay.payload(%{
        requests: [request("r1", "main", 0, 100)],
        calls: [],
        turns: [],
        roster: roster(),
        now: at(1_000),
        main_goal: "Build an F1 telemetry replay."
      })

    assert [main, sub] = payload.agents
    assert %{goal: "Build an F1 telemetry replay.", goal_inferred: true} = main
    assert %{goal: "Trace the request flow end to end.", goal_inferred: false} = sub
  end

  test "a request carries how its output divided, and a call what it was for" do
    payload =
      SessionReplay.payload(%{
        requests: [
          request("r1", "main", 0, 900, %{first_byte_at: at(200), class: "main"}),
          request("r2", "main", 1000, 1500)
        ],
        calls: [call("main", "Read", 900, 1000, %{id: "c1", result_chars: 4200})],
        turns: [],
        roster: roster(),
        now: at(2_000),
        profiles: %{"r1" => %{reasoning: 40, text: 0, tool: 60}},
        call_labels: %{"c1" => "Read the router to find the replay route."}
      })

    assert [
             [0, 0, 900, 100, 10, 0, nil, nil, 200, 40, 0, 60, "main", nil, nil],
             # No profile and no first byte: zeros and nils, never a guess.
             [0, 1000, 1500, 100, 10, 0, nil, nil, nil, 0, 0, 0, nil, nil, nil]
           ] = payload.requests

    assert payload.calls == [
             [
               0,
               "Read",
               900,
               1000,
               false,
               nil,
               "Read the router to find the replay route.",
               4200,
               nil
             ]
           ]
  end

  describe "money" do
    defp priced_payload(costs) do
      SessionReplay.payload(%{
        requests: [
          request("r1", "main", 0, 900),
          request("r2", "main", 1000, 1500),
          request("r3", "sub", 1600, 2000),
          request("r4", "sub", 2100, 2200)
        ],
        calls: [],
        turns: [],
        roster: roster(),
        now: at(3_000),
        costs: costs
      })
    end

    test "an agent's cost is the sum of its priced requests, formatted like the money cell" do
      payload =
        priced_payload(%{
          "r1" => Decimal.new("1.20"),
          "r2" => Decimal.new("0.0034"),
          "r3" => Decimal.new("1234.5"),
          "r4" => Decimal.new("0.5")
        })

      assert [%{cost: "$1.20", unpriced: 0}, %{cost: "$1,235.00", unpriced: 0}] = payload.agents
    end

    test "an unpriced request is absence: nil on its row, not a zero, and counted on its agent" do
      payload =
        priced_payload(%{"r1" => Decimal.new("0.40"), "r2" => nil, "r3" => nil, "r4" => nil})

      # The sub-agent has nothing priced at all: no label, never "$0.00".
      assert [%{cost: "$0.40", unpriced: 1}, %{cost: nil, unpriced: 2}] = payload.agents

      assert payload.requests |> Enum.map(&Enum.at(&1, 13)) |> Enum.sort_by(&is_nil/1) ==
               [0.4, nil, nil, nil]
    end

    test "a sub-cent total reads as under a cent, not free" do
      payload = priced_payload(%{"r1" => Decimal.new("0.001")})

      assert [%{cost: "<$0.01"} | _] = payload.agents
    end

    test "a running request is not unpriced yet" do
      payload =
        SessionReplay.payload(%{
          requests: [request("r1", "main", 0, nil, %{pending?: true})],
          calls: [],
          turns: [],
          roster: roster(),
          now: at(500),
          costs: %{}
        })

      assert [%{cost: nil, unpriced: 0} | _] = payload.agents
    end
  end

  describe "exits" do
    test "every request, turn and call carries its Drill href when the session is named" do
      payload =
        SessionReplay.payload(%{
          requests: [request("r1", "main", 0, 900)],
          calls: [call("main", "Read", 900, 1000, %{id: "c1", turn_id: "t1"})],
          turns: [turn("main", "main", 0, 900, %{turn_id: "t1"})],
          roster: roster(),
          now: at(2_000),
          session_id: "s1"
        })

      assert [[_, _, _, _, _, _, _, _, _, _, _, _, _, nil, "/requests/r1"]] = payload.requests
      assert [[_, _, _, _, _, _, _, _, call_href]] = payload.calls
      assert call_href == IxwayWeb.Drill.to({:session, "s1", turn: "t1", call: "c1"})
      assert [[_, _, _, _, _, _, _, "t1", turn_href, _, _]] = payload.turns
      assert turn_href == IxwayWeb.Drill.to({:session, "s1", turn: "t1"})
    end
  end

  test "a session with no requests sends an empty replay" do
    assert %{agents: [], requests: [], span_ms: 0} =
             SessionReplay.payload(%{
               requests: [],
               calls: [],
               turns: [],
               roster: roster(),
               now: @t0
             })
  end

  # Codex in code mode sends one `exec` whose program made the real calls:
  # the replay names the call by its program's first call, as the table does.
  test "a code-mode program is named by the call it made, not exec" do
    program =
      call("main", "exec", 100, 300, %{
        operation: %{label: "ixway_demo · describe_schema", source: %{kind: "mcp"}, more: 0}
      })

    payload =
      SessionReplay.payload(%{
        requests: [request("r1", "main", 0, 900)],
        calls: [program, call("main", "exec", 400, 500)],
        turns: [],
        roster: roster(),
        now: at(9_999)
      })

    assert Enum.map(payload.calls, &Enum.at(&1, 1)) == ["ixway_demo · describe_schema", "exec"]
  end
end
