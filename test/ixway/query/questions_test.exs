defmodule Ixway.Query.QuestionsTest do
  @moduledoc """
  The five worked questions of the query design (ADR-0068), written as
  specs and run over a committed corpus on the real query repo — spec → SQL
  → result — plus the bounds the executor and planner add: the scope
  predicate, the row cap, the statement timeout, and the per-user semaphore.

  Q2 (attributions) and Q5's activity half (turns, through the
  `session.user` join) run over the same corpus too.
  """

  use Ixway.QueryCase, async: false

  alias Ixway.Query.{Executor, Filter, Planner, Presenter}

  setup do
    now = DateTime.utc_now()
    ids = seed_corpus(now)
    {:ok, Map.put(ids, :now, now)}
  end

  describe "Q1 — spend by day and model over the last week" do
    @q1 %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "group_by" => [%{"time" => "day"}, "model"],
      "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}],
      "order_by" => [%{"time" => "asc"}],
      "shape" => "timeseries"
    }

    test "answers as a timeseries with one series per model" do
      assert {:ok, result} = Query.run(@q1, Scope.universal())
      assert result.shape == :timeseries
      # The spec's own columns first, then the unpriced count the planner
      # adds beside summed money — which a timeseries does not chart.
      assert Enum.map(result.columns, & &1.name) == [
               "time",
               "model",
               "spend",
               "unpriced_cost_usd"
             ]

      by_model = Map.new(result.series, &{&1.key, &1.points})
      assert Map.keys(by_model) |> Enum.sort() == ["haiku", "opus"]

      # opus: $1 + $3 today, $10 three days ago; haiku: $0.50 thirty-six hours
      # ago and today's unpriced failure, whose sum is null rather than a zero
      # (36 h keeps the two in different day buckets at any hour of the day,
      # and the two opus rows sit seconds apart so they share one at any).
      assert by_model["opus"] |> Enum.map(&elem(&1, 1)) |> Enum.sort() == ["10.00", "4.00"]
      assert by_model["haiku"] |> Enum.map(&elem(&1, 1)) == ["0.50", nil]

      # The null bucket says why it is null: one request nobody could price.
      assert [%{"unpriced_cost_usd" => 1}] =
               Enum.filter(result.rows, &(&1["model"] == "haiku" and is_nil(&1["spend"])))

      # Money is a decimal string (or null), never a float.
      assert Enum.all?(result.rows, &(is_binary(&1["spend"]) or is_nil(&1["spend"])))
    end

    test "carries every literal as a bound parameter and names only ixq_ views" do
      {:ok, spec} = Spec.parse(@q1)
      {:ok, plan} = Planner.plan(spec, Scope.universal())
      {sql, params} = Planner.to_sql(plan)

      assert sql =~ ~s(FROM "ixq_requests")
      refute sql =~ "gateway_requests"
      assert Enum.any?(params, &match?(%DateTime{}, &1))
    end
  end

  describe "Q3 — error rate by hour and backend over the last day" do
    @q3 %{
      "from" => "requests",
      "time_range" => %{"last" => "1d"},
      "group_by" => [%{"time" => "hour"}, "backend"],
      "aggregate" => [%{"error_rate" => true}, %{"count" => true}],
      "shape" => "timeseries"
    }

    test "reports the failed haiku call as beta's error rate" do
      assert {:ok, result} = Query.run(@q3, Scope.universal())
      assert result.shape == :timeseries

      beta = Enum.filter(result.rows, &(&1["backend"] == "beta"))
      # Yesterday's ok haiku call is outside the 1d window... unless the
      # hour boundary keeps it; either way, the error hour is 1.0.
      assert Enum.any?(beta, &(&1["error_rate"] == 1.0 and &1["count"] == 1))

      alpha = Enum.filter(result.rows, &(&1["backend"] == "alpha"))
      assert Enum.all?(alpha, &(&1["error_rate"] == 0.0))
      assert Enum.sum(Enum.map(alpha, & &1["count"])) == 2
    end
  end

  describe "Q4 — ttft percentiles by model for one key's streamed requests" do
    @q4 %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "where" => %{
        "and" => [%{"key" => %{"eq" => "claude-code"}}, %{"stream" => %{"eq" => true}}]
      },
      "group_by" => ["model"],
      "aggregate" => [%{"p50" => "ttft_ms"}, %{"p95" => "ttft_ms"}, %{"count" => true}],
      "order_by" => [%{"p95_ttft_ms" => "desc"}],
      "shape" => "bar"
    }

    test "interpolates percentiles over the key's streamed rows only" do
      assert {:ok, result} = Query.run(@q4, Scope.universal())

      # Three measures cannot be one bar chart; the presenter says so.
      assert result.shape == :table
      assert Enum.any?(result.notes, &(&1 =~ "bar needs"))

      assert [opus, haiku] = result.rows
      assert opus["model"] == "opus"
      assert opus["count"] == 2
      assert_in_delta opus["p50_ttft_ms"], 200.0, 0.01
      assert_in_delta opus["p95_ttft_ms"], 290.0, 0.01
      # The unstreamed error row is excluded; beta's opus row is another key.
      assert haiku == %{
               "model" => "haiku",
               "count" => 1,
               "p50_ttft_ms" => 50.0,
               "p95_ttft_ms" => 50.0
             }
    end

    test "drills a grouped row to the requests dashboard with its keys as filters" do
      {:ok, result} = Query.run(@q4, Scope.universal())
      [opus | _] = result.rows

      assert {:requests, filter} = Presenter.drill(result, opus)
      assert {:model, :eq, "opus"} in Filter.leaves(filter)
      assert {:key, :eq, "claude-code"} in Filter.leaves(filter)
      assert filter.time_range == %{window: :week, from: nil, to: nil}
    end
  end

  describe "Q5 — spend by user is answerable from the rollups; activity uses the session join" do
    test "spend by user pins the user partition" do
      spec = %{
        "from" => "spend",
        "time_range" => %{"last" => "30d"},
        "group_by" => ["user"],
        "aggregate" => [%{"sum" => "cost_usd"}]
      }

      assert {:ok, result} = Query.run(spec, Scope.universal())
      assert [%{"user" => "u_1", "sum_cost_usd" => "4.50"}] = result.rows

      # The pin is in the plan, not the caller's spec.
      assert {:dimension, :eq, "user"} in Filter.leaves(result.spec.filter)
    end

    test "spend without a partition field defaults to model and never sums partitions twice" do
      spec = %{
        "from" => "spend",
        "time_range" => %{"last" => "30d"},
        "aggregate" => [%{"sum" => "cost_usd"}]
      }

      assert {:ok, result} = Query.run(spec, Scope.universal())
      assert [%{"sum_cost_usd" => "4.50"}] = result.rows
    end

    test "spend naming two partitions is refused with a path" do
      spec = %{
        "from" => "spend",
        "group_by" => ["user", "model"],
        "aggregate" => [%{"sum" => "cost_usd"}]
      }

      assert {:error, {:invalid, [%{path: "group_by", message: message}]}} =
               Query.run(spec, Scope.universal())

      assert message =~ "user and model"
    end

    test "which activities cost the most for one user, through the session join", %{
      turns: turns
    } do
      spec = %{
        "from" => "turns",
        "time_range" => %{"last" => "30d"},
        "where" => %{"session.user" => %{"eq" => "u_1"}},
        "group_by" => ["activity"],
        "aggregate" => [%{"sum" => "attributed_tokens"}, %{"count" => true}],
        "order_by" => [%{"sum_attributed_tokens" => "desc"}],
        "shape" => "pie"
      }

      assert {:ok, result} = Query.run(spec, Scope.universal())
      assert result.shape == :pie

      # implement: the first opus request's 1,200 attributed tokens;
      # research: the second's 500. The beta session's turn is u_2's.
      assert result.rows == [
               %{"activity" => "implement", "sum_attributed_tokens" => 1_200, "count" => 1},
               %{"activity" => "research", "sum_attributed_tokens" => 500, "count" => 1}
             ]

      {:ok, parsed} = Spec.parse(spec)
      {:ok, plan} = Planner.plan(parsed, Scope.universal())
      {sql, params} = Planner.to_sql(plan)
      assert sql =~ ~r/LEFT OUTER JOIN "ixq_sessions" AS \w+ ON/
      assert "u_1" in params

      # The turn itself is reachable, and a session's turns from the other side.
      assert {:ok, %{rows: [row]}} =
               Query.run(
                 %{
                   "from" => "turns",
                   "time_range" => %{"last" => "30d"},
                   "where" => %{"id" => turns.t1}
                 },
                 Scope.universal()
               )

      assert row["activity"] == "implement"
      assert row["summary"] == "ixq-add login"
      assert row["keywords"] == "auth, login"
      assert row["labeled"] == true
      assert row["model"] == "opus"
      assert row["key"] == "claude-code"
      assert row["request_cost_usd"] == "1.00"
    end

    test "a one-to-many join is refused with the entity to query instead" do
      assert {:error, {:invalid, [%{path: "where.requests.model", message: message}]}} =
               Query.run(
                 %{
                   "from" => "sessions",
                   "time_range" => %{"last" => "7d"},
                   "where" => %{"requests.model" => %{"eq" => "opus"}}
                 },
                 Scope.universal()
               )

      assert message =~ "unknown field"

      assert {:error, {:invalid, [%{path: "group_by[0]", message: message}]}} =
               Query.run(
                 %{
                   "from" => "sessions",
                   "time_range" => %{"last" => "7d"},
                   "group_by" => ["requests.model"],
                   "aggregate" => [%{"count" => true}]
                 },
                 Scope.universal()
               )

      assert message =~ "one-to-many"
    end
  end

  describe "Q2 — the sessions that spent the most tokens on tool results" do
    test "sums live attributions in the tool_results bucket per session", %{
      alpha_session: alpha,
      beta_session: beta
    } do
      spec = %{
        "from" => "attributions",
        "time_range" => %{"last" => "30d"},
        "where" => %{
          "and" => [
            %{"bucket" => %{"eq" => "tool_results"}},
            %{"direction" => %{"eq" => "input"}}
          ]
        },
        "group_by" => ["session"],
        "aggregate" => [%{"sum" => "tokens", "as" => "tool_result_tokens"}],
        "order_by" => [%{"tool_result_tokens" => "desc"}],
        "limit" => 10,
        "shape" => "table"
      }

      assert {:ok, result} = Query.run(spec, Scope.universal())

      assert result.rows == [
               %{"session" => alpha, "tool_result_tokens" => 1_500},
               %{"session" => beta, "tool_result_tokens" => 100}
             ]

      # The user text block is not a tool result; the bucket is the
      # composition page's CASE, so filtering by it and grouping by it agree.
      assert {:ok, by_bucket} =
               Query.run(
                 %{
                   "from" => "attributions",
                   "time_range" => %{"last" => "30d"},
                   "group_by" => ["bucket"],
                   "aggregate" => [%{"sum" => "tokens"}]
                 },
                 Scope.universal()
               )

      assert Map.new(by_bucket.rows, &{&1["bucket"], &1["sum_tokens"]}) == %{
               "tool_results" => 1_600,
               "user" => 200
             }

      # A joined field works from the attribution side too: tool result
      # tokens by the request's model.
      assert {:ok, %{rows: [%{"request.model" => "opus", "sum_tokens" => 1_600}]}} =
               Query.run(
                 %{
                   "from" => "attributions",
                   "time_range" => %{"last" => "30d"},
                   "where" => %{"bucket" => "tool_results"},
                   "group_by" => ["request.model"],
                   "aggregate" => [%{"sum" => "tokens"}]
                 },
                 Scope.universal()
               )
    end
  end

  describe "shapes" do
    test "a pie wants one key and one additive measure; a percentile pie is refused" do
      base = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "group_by" => ["model"],
        "shape" => "pie"
      }

      assert {:ok, pie} =
               Query.run(Map.put(base, "aggregate", [%{"sum" => "cost_usd"}]), Scope.universal())

      assert pie.shape == :pie

      # A pie sums its parts, so a percentile is refused outright (it used to
      # fall back to a table with a note; Ixway.Query.Honesty, rule 1).
      assert {:error, {:invalid, [%{path: "aggregate[0]", message: message}]}} =
               Query.run(Map.put(base, "aggregate", [%{"p95" => "ttft_ms"}]), Scope.universal())

      assert message =~ "cannot be summed or stacked"
    end

    test "a histogram buckets one measure's distribution with width_bucket" do
      spec = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "aggregate" => [%{"avg" => "ttft_ms"}],
        "shape" => "histogram",
        "bins" => 4
      }

      assert {:ok, result} = Query.run(spec, Scope.universal())
      assert result.shape == :histogram
      assert Enum.map(result.columns, & &1.name) == ["bin", "from", "to", "count"]

      # ttft: 50, 100, 200, 300 (the error row has none). Four bins over
      # 50..300 are 62.5 wide; the top value lands in the last bin, not a fifth.
      assert Enum.map(result.rows, &{&1["bin"], &1["count"]}) == [{1, 2}, {3, 1}, {4, 1}]
      assert [%{"from" => 50.0, "to" => 112.5} | _] = result.rows
      assert Enum.sum(Enum.map(result.rows, & &1["count"])) == 4

      {:ok, parsed} = Spec.parse(spec)
      assert parsed.bins == 4
      assert Spec.to_map(parsed)["bins"] == 4
      {:ok, plan} = Planner.plan(parsed, Scope.universal())
      {sql, params} = Planner.to_sql(plan)
      assert sql =~ "width_bucket"
      assert 4 in params
      refute sql =~ "gateway_requests"

      # A histogram with a group key or two measures is not one; it is shown as a table.
      assert {:ok, table} = Query.run(Map.put(spec, "group_by", ["model"]), Scope.universal())
      assert table.shape == :table
      assert Enum.any?(table.notes, &(&1 =~ "histogram needs"))

      assert {:error, {:invalid, [%{path: "bins"}]}} =
               Query.run(Map.put(spec, "bins", 0), Scope.universal())
    end
  end

  describe "prose" do
    test "a prose cell is cut at 160 characters unless the caller asks for it whole" do
      long = String.duplicate("x", 300)

      Ixway.Repo.query!(
        "UPDATE work_products SET detail = $1 WHERE title = 'ixq-add login'",
        [long]
      )

      spec = %{"from" => "work_products", "time_range" => %{"last" => "7d"}}
      assert {:ok, %{rows: [row]}} = Query.run(spec, Scope.universal())
      assert String.length(row["detail"]) == 161
      assert String.ends_with?(row["detail"], "…")

      assert {:ok, %{rows: [row]}} = Query.run(spec, Scope.universal(), prose_chars: :infinity)
      assert row["detail"] == long

      assert {:ok, %{rows: [row]}} = Query.run(spec, Scope.universal(), prose_chars: 10)
      assert row["detail"] == String.duplicate("x", 10) <> "…"
    end
  end

  describe "the plane's other entities" do
    test "tool calls, work products, outputs and agents answer over the corpus", %{
      alpha_session: alpha,
      output: output
    } do
      assert {:ok, calls} =
               Query.run(
                 %{
                   "from" => "tool_calls",
                   "time_range" => %{"last" => "7d"},
                   "group_by" => ["tool_name"],
                   "aggregate" => [
                     %{"count" => true},
                     %{"error_rate" => true},
                     %{"sum" => "result_bytes"}
                   ],
                   "order_by" => [%{"tool_name" => "asc"}]
                 },
                 Scope.universal()
               )

      assert calls.rows == [
               %{
                 "tool_name" => "Bash",
                 "count" => 1,
                 "error_rate" => 0.0,
                 "sum_result_bytes" => 4_000
               },
               %{
                 "tool_name" => "Read",
                 "count" => 1,
                 "error_rate" => 1.0,
                 "sum_result_bytes" => nil
               }
             ]

      assert {:ok, %{rows: [product]}} =
               Query.run(
                 %{"from" => "work_products", "time_range" => %{"last" => "7d"}},
                 Scope.universal()
               )

      assert product["kind"] == "code_change"
      assert product["session"] == alpha
      assert product["output"] == output

      assert {:ok, %{rows: [row]}} =
               Query.run(
                 %{
                   "from" => "outputs",
                   "time_range" => %{"last" => "7d"},
                   "where" => %{"session.user" => "u_1"}
                 },
                 Scope.universal()
               )

      assert row["kind"] == "commit"
      assert row["locator"] == "ixq0000deadbeef"
      assert row["key"] == "claude-code"
      refute Map.has_key?(row, "evidence")

      assert {:ok, %{rows: [%{"count" => 2}]}} =
               Query.run(
                 %{
                   "from" => "agents",
                   "time_range" => %{"last" => "7d"},
                   "aggregate" => [%{"count" => true}]
                 },
                 Scope.universal()
               )
    end

    test "a call's invocation and a subagent's type are query fields (ADR-0289)", %{
      alpha_session: alpha,
      alpha_agent: alpha_agent,
      now: now
    } do
      at = DateTime.truncate(now, :microsecond)
      naive = DateTime.to_naive(at)
      child = Ecto.UUID.generate()
      dump = &Ecto.UUID.dump!/1

      call = fn use_id, name, kind, invoked ->
        %{
          id: dump.(Ecto.UUID.generate()),
          session_id: dump.(alpha),
          agent_id: dump.(alpha_agent),
          tool_use_id: use_id,
          tool_name: name,
          invoked_kind: kind,
          invoked_name: invoked,
          inserted_at: naive,
          updated_at: naive
        }
      end

      Ixway.Repo.insert_all("tool_calls", [
        call.("ixq-skill", "Skill", "skill", "line-stats"),
        call.("ixq-spawn", "Agent", "agent_type", "Explore")
      ])

      Ixway.Repo.insert_all("agents", [
        %{
          id: dump.(child),
          session_id: dump.(alpha),
          agent_key: "ixq-child",
          kind: "subagent",
          spawning_tool_use_id: "ixq-spawn",
          spawn_confidence: "verified",
          spawn_method: "prompt_sha256",
          first_seen_at: at,
          last_seen_at: at,
          inserted_at: at,
          updated_at: at
        }
      ])

      assert {:ok, %{rows: rows}} =
               Query.run(
                 %{
                   "from" => "tool_calls",
                   "time_range" => %{"last" => "7d"},
                   "where" => %{"invoked_kind" => ["skill", "agent_type"]},
                   "group_by" => ["invoked_kind", "invoked_name"],
                   "aggregate" => [%{"count" => true}],
                   "order_by" => [%{"invoked_kind" => "asc"}]
                 },
                 Scope.universal()
               )

      assert rows == [
               %{"invoked_kind" => "agent_type", "invoked_name" => "Explore", "count" => 1},
               %{"invoked_kind" => "skill", "invoked_name" => "line-stats", "count" => 1}
             ]

      assert {:ok, %{rows: agents}} =
               Query.run(
                 %{"from" => "agents", "time_range" => %{"last" => "7d"}},
                 Scope.universal()
               )

      # The child's type comes from the call that spawned it; the main loop
      # and the beta agent name none.
      assert Enum.find(agents, &(&1["id"] == child))["agent_type"] == "Explore"
      assert Enum.find(agents, &(&1["id"] == alpha_agent))["agent_type"] == nil
    end

    test "the lookups answer without a time range", %{units: units, principals: principals} do
      assert {:ok, %{rows: rows}} =
               Query.run(
                 %{"from" => "org_units", "where" => %{"path" => %{"starts_with" => "ixq-"}}},
                 Scope.universal()
               )

      by_name = Map.new(rows, &{&1["name"], &1})
      assert by_name["ixq-eng"]["members"] == 0
      assert by_name["ixq-beta-eng"]["members"] == 1
      assert by_name["ixq-platform"]["parent"] == units.eng

      assert {:ok, %{rows: rows}} =
               Query.run(
                 %{"from" => "principals", "where" => %{"name" => %{"starts_with" => "ixq-"}}},
                 Scope.universal()
               )

      assert Map.new(rows, &{&1["name"], &1["org_unit"]}) == %{
               "ixq-Ada" => units.platform,
               "ixq-Bob" => units.beta_eng
             }

      assert Enum.find(rows, &(&1["name"] == "ixq-Ada"))["id"] == principals.ada

      assert {:ok, %{rows: [%{"count" => _}]}} =
               Query.run(
                 %{"from" => "prices", "aggregate" => [%{"count" => true}]},
                 Scope.universal()
               )

      for entity <- ~w(runs spans outcomes artifacts feedback) do
        assert {:ok, %{rows: [%{"count" => 0}]}} =
                 Query.run(
                   %{
                     "from" => entity,
                     "time_range" => %{"last" => "7d"},
                     "aggregate" => [%{"count" => true}]
                   },
                   Scope.universal()
                 )
      end
    end
  end

  describe "scope" do
    test "a project list is injected before the caller's where and cannot be widened", %{
      alpha_key: _
    } do
      count = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "aggregate" => [%{"count" => true}]
      }

      assert {:ok, all} = Query.run(count, Scope.universal())
      assert [%{"count" => 5}] = all.rows

      assert {:ok, beta} = Query.run(count, %{Scope.universal() | projects: [beta_project()]})
      assert [%{"count" => 1}] = beta.rows

      # A where clause naming another project's key finds nothing.
      leak = Map.put(count, "where", %{"key" => %{"eq" => "claude-code"}})
      assert {:ok, none} = Query.run(leak, %{Scope.universal() | projects: [beta_project()]})
      assert [%{"count" => 0}] = none.rows

      assert {:ok, nothing} = Query.run(count, %{Scope.universal() | projects: []})
      assert [%{"count" => 0}] = nothing.rows
    end

    test "sessions and keys carry the predicate too" do
      sessions = %{
        "from" => "sessions",
        "time_range" => %{"last" => "7d"},
        "aggregate" => [%{"count" => true}]
      }

      assert {:ok, %{rows: [%{"count" => 1}]}} =
               Query.run(sessions, %{Scope.universal() | projects: [alpha_project()]})

      keys = %{"from" => "keys", "aggregate" => [%{"count" => true}]}

      assert {:ok, %{rows: [%{"count" => 1}]}} =
               Query.run(keys, %{Scope.universal() | projects: [alpha_project()]})
    end
  end

  describe "bounds" do
    # Regression: a spec's own `limit` used to read as "truncated at
    # the row cap". The cap is the operator's; the limit is the reader's.
    @tag :regression
    test "a reader's own limit is not truncation, and the row cap is" do
      spec = %{"from" => "requests", "time_range" => %{"last" => "7d"}, "limit" => 2}
      assert {:ok, result} = Query.run(spec, Scope.universal())
      assert result.row_count == 2
      refute result.truncated
      assert result.more

      assert {:ok, whole} = Query.run(Map.delete(spec, "limit"), Scope.universal())
      assert whole.row_count == 5
      refute whole.truncated
      refute whole.more

      {:ok, unlimited} = Spec.parse(Map.delete(spec, "limit"))
      {:ok, plan} = Planner.plan(unlimited, Scope.universal(), row_cap: 3)
      assert {:ok, run} = Executor.run(plan)
      assert length(run.rows) == 3
      assert run.truncated and run.more

      {:ok, over} = Spec.parse(Map.put(spec, "limit", 50_000))
      {:ok, plan} = Planner.plan(over, Scope.universal(), row_cap: 3)
      assert {:ok, %{truncated: true, more: true}} = Executor.run(plan)

      assert %{"truncated" => true, "more" => true} =
               run
               |> Presenter.present()
               |> Presenter.to_map()
               |> Jason.encode!()
               |> Jason.decode!()
    end

    # Regression: `sum(cost_usd) desc` ranked the unpriced Ollama
    # models above every priced one — Postgres sorts NULL first under DESC.
    @tag :regression
    test "ordering by a nullable measure puts the null rows last in either direction" do
      spec = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "where" => %{"stream" => %{"eq" => false}},
        "group_by" => ["model"],
        "aggregate" => [%{"sum" => "cost_usd"}],
        "order_by" => [%{"sum_cost_usd" => "desc"}]
      }

      assert {:ok, desc} = Query.run(spec, Scope.universal())

      assert Enum.map(desc.rows, &{&1["model"], &1["sum_cost_usd"]}) ==
               [{"opus", "10.00"}, {"haiku", nil}]

      asc = Map.put(spec, "order_by", [%{"sum_cost_usd" => "asc"}])
      assert {:ok, result} = Query.run(asc, Scope.universal())
      assert Enum.map(result.rows, & &1["model"]) == ["opus", "haiku"]

      # The default order — the first aggregate, descending — is the same rule.
      assert {:ok, default} = Query.run(Map.delete(spec, "order_by"), Scope.universal())
      assert Enum.map(default.rows, & &1["model"]) == ["opus", "haiku"]
    end

    test "the operator's row cap bounds a larger request" do
      {:ok, spec} = Spec.parse(%{"from" => "requests", "limit" => 50_000})
      {:ok, plan} = Planner.plan(spec, Scope.universal(), row_cap: 3)
      assert plan.limit == 3
    end

    test "an ungrouped row never carries the error body, only its type" do
      spec = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "where" => %{"status" => %{"neq" => "ok"}}
      }

      assert {:ok, %{rows: [row]}} = Query.run(spec, Scope.universal())
      assert row["error_type"] == "overloaded_error"
      refute Enum.any?(Map.values(row), &(is_binary(&1) and &1 =~ "secret body"))
      refute Map.has_key?(row, "error")
    end

    test "the server's statement timeout cancels a slow query and the pool stays healthy" do
      import Ecto.Query

      {:ok, spec} =
        Spec.parse(%{
          "from" => "requests",
          "time_range" => %{"last" => "7d"},
          "aggregate" => [%{"count" => true}]
        })

      {:ok, plan} = Planner.plan(spec, Scope.universal())

      slow = %{
        plan
        | query:
            from(r in "ixq_requests",
              select: %{"count" => fragment("(SELECT count(*) FROM pg_sleep(5))")}
            )
      }

      assert {:error, :timeout} = Executor.run(slow, statement_timeout_ms: 100)
      assert {:ok, %{rows: [%{"count" => 5}]}} = Executor.run(plan)
    end

    test "a second query under the same scope is busy, and a dead holder releases the slot" do
      {:ok, spec} = Spec.parse(%{"from" => "keys", "aggregate" => [%{"count" => true}]})
      {:ok, plan} = Planner.plan(spec, Scope.universal())
      key = Scope.key(Scope.universal())

      parent = self()

      holder =
        spawn(fn ->
          :ok = GenServer.call(Executor, {:acquire, key})
          send(parent, :held)

          receive do
            :finish -> :ok
          end
        end)

      on_exit(fn -> Process.exit(holder, :kill) end)
      assert_receive :held
      assert Executor.busy?(Scope.universal())
      assert {:error, :busy} = Executor.run(plan)

      ref = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^ref, :process, ^holder, :killed}
      Ixway.TestSync.await(Executor, fn -> not Executor.busy?(Scope.universal()) end)

      refute Executor.busy?(Scope.universal())
      assert {:ok, _} = Executor.run(plan)
    end

    test "every run emits telemetry with its outcome and result id" do
      test_pid = self()
      handler = {__MODULE__, :telemetry}

      :telemetry.attach(
        handler,
        [:ixway, :query, :run],
        fn _e, m, meta, _ -> send(test_pid, {:run, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, result} =
               Query.run(
                 %{"from" => "projects", "aggregate" => [%{"count" => true}]},
                 Scope.universal()
               )

      assert_receive {:run, %{rows: 1}, %{entity: :projects, outcome: :ok, result_id: id}}
      assert id == result.result_id
    end
  end
end
