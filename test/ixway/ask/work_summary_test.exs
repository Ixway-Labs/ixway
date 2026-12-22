defmodule Ixway.Ask.WorkSummaryTest do
  use Ixway.QueryCase, async: false
  alias Ixway.Ask.{Tools, WorkSummary}
  alias Ixway.Repo

  setup do
    now = DateTime.utc_now()
    ids = seed_corpus(now)

    {:ok,
     now: now,
     ids: ids,
     opts: %{now: now, row_cap: 100, scope: Scope.restrict(Scope.universal(), [alpha_project()])}}
  end

  test "work ranges reject missing, empty, ignored and conflicting shapes", %{opts: opts} do
    invalid = [
      nil,
      %{},
      %{"this_week" => true},
      %{"window" => nil},
      %{"window" => "all"},
      %{"window" => "this_week", "last" => "7d"},
      %{"last" => "7d", "extra" => true},
      %{"from" => "2026-10-05T00:00:00Z"},
      %{"from" => "2026-10-07T00:00:00Z", "to" => "2026-10-05T00:00:00Z"}
    ]

    for range <- invalid do
      assert {:error, _} = Tools.validate("get_work_summary", %{"time_range" => range})
      assert {:error, _} = WorkSummary.read(%{"time_range" => range}, opts)
    end
  end

  test "calendar and rolling ranges resolve to explicit bounds at the question clock", %{
    opts: opts
  } do
    opts = %{opts | now: ~U[2026-10-07 18:00:00Z]}

    assert {:ok, :get_work_summary, args} =
             Tools.validate("get_work_summary", %{"time_range" => %{"window" => "this_week"}})

    assert {:ok, calendar, _} = WorkSummary.read(args, opts)

    assert calendar.time_range == %{
             "from" => "2026-10-05T00:00:00Z",
             "to" => "2026-10-07T18:00:00Z"
           }

    assert {:ok, rolling, _} = WorkSummary.read(%{"time_range" => %{"last" => "7d"}}, opts)

    assert rolling.time_range == %{
             "from" => "2026-09-30T18:00:00Z",
             "to" => "2026-10-07T18:00:00Z"
           }

    assert Enum.all?(
             calendar.queries,
             &(&1["time_range"] == calendar.time_range or &1["from"] == "sessions")
           )
  end

  test "work packet stays scoped and holds dated evidence and rerunnable specs", %{
    opts: opts,
    ids: ids
  } do
    assert {:ok, payload, held} = WorkSummary.read(%{"time_range" => %{"last" => "7d"}}, opts)
    assert Enum.map(payload.sections.sessions.rows, & &1["id"]) == [ids.alpha_session]
    refute Enum.any?(payload.sections.sessions.rows, &(&1["id"] == ids.beta_session))
    assert payload.coverage.active_sessions_returned == 1
    assert payload.coverage.labeled_turns_returned > 0
    assert payload.coverage.work_products_returned > 0
    assert map_size(held) >= 5
    assert Enum.all?(payload.queries, &match?({:ok, _}, Spec.parse(&1)))
    assert byte_size(Tools.encode(payload)) <= 65_536
  end

  test "compact output evidence prioritizes delivery and discloses exact held/model denominators",
       %{opts: opts, ids: ids} do
    now = opts.now |> DateTime.add(-1, :second) |> DateTime.to_naive()

    Repo.insert_all(
      "outputs",
      for n <- 1..30 do
        %{
          id: Ecto.UUID.dump!(Ecto.UUID.generate()),
          project_id: Ecto.UUID.dump!(alpha_project()),
          session_id: Ecto.UUID.dump!(ids.alpha_session),
          agent_id: Ecto.UUID.dump!(ids.alpha_agent),
          turn_id: Ecto.UUID.dump!(ids.turns.t1),
          tool_call_id: Ecto.UUID.dump!(ids.tool_calls.ok),
          tool_use_id: "ixq-file-#{n}",
          kind: "file",
          locator_kind: "path",
          locator: "ixq-files/#{n}.ex",
          title: String.duplicate("an edited file ", 20),
          provenance: "result",
          confidence: "exact",
          evidence: %{},
          observed_at: now,
          inserted_at: now,
          updated_at: now
        }
      end
    )

    assert {:ok, payload, held} = WorkSummary.read(%{"time_range" => %{"last" => "7d"}}, opts)
    assert hd(payload.sections.outputs.rows)["kind"] == "commit"
    assert payload.coverage.output_kinds_in_held_rows == %{"commit" => 1, "file" => 30}
    assert payload.coverage.section_counts.outputs.held_rows == 31

    assert payload.coverage.section_counts.outputs.model_rows ==
             length(payload.sections.outputs.rows)

    assert payload.sections.outputs.omitted_from_model ==
             31 - length(payload.sections.outputs.rows)

    assert Map.fetch!(held, payload.sections.outputs.result_id).row_count == 31
    refute Map.has_key?(hd(payload.sections.outputs.rows), "provenance")
    assert byte_size(Tools.encode(payload)) <= 65_536
  end

  test "limited session selection cannot be disclosed as the total population", %{opts: opts} do
    opts = %{opts | scope: Scope.universal()}

    assert {:ok, payload, _} =
             WorkSummary.read(%{"time_range" => %{"last" => "7d"}, "limit" => 1}, opts)

    assert payload.coverage.active_sessions_returned == 1
    refute payload.coverage.active_session_list_is_total
    assert payload.coverage.section_counts.active_sessions.more
  end

  test "active old sessions are included and start-time compatibility remains explicit", %{
    opts: opts,
    ids: ids
  } do
    Repo.query!("UPDATE sessions SET started_at = $2 WHERE id = $1", [
      Ecto.UUID.dump!(ids.alpha_session),
      DateTime.add(opts.now, -8, :day)
    ])

    assert {:ok, payload, _} = WorkSummary.read(%{"time_range" => %{"last" => "7d"}}, opts)
    assert Enum.any?(payload.sections.sessions.rows, &(&1["id"] == ids.alpha_session))

    assert {:ok, result} =
             Query.run(%{"from" => "sessions", "time_range" => %{"last" => "7d"}}, opts.scope,
               now: opts.now
             )

    refute Enum.any?(result.rows, &(&1["id"] == ids.alpha_session))
  end

  test "work time ignores the day a product label was inserted", %{opts: opts, ids: ids} do
    Repo.query!("UPDATE work_products SET inserted_at = $2 WHERE output_id = $1", [
      Ecto.UUID.dump!(ids.output),
      DateTime.add(opts.now, -10, :day)
    ])

    assert {:ok, work} =
             Query.run(
               %{
                 "from" => "work_products",
                 "time_field" => "work_at",
                 "time_range" => %{"last" => "7d"}
               },
               opts.scope,
               now: opts.now
             )

    assert Enum.any?(work.rows, &(&1["output"] == ids.output))

    assert {:ok, labels} =
             Query.run(
               %{"from" => "work_products", "time_range" => %{"last" => "7d"}},
               opts.scope,
               now: opts.now
             )

    refute Enum.any?(labels.rows, &(&1["output"] == ids.output))
  end

  test "unknown clocks and unbounded offsets cannot enter the planner" do
    for clock <- ["content", "key.role", %{}, 42, "';DROP TABLE sessions"] do
      assert {:error, _} = Spec.parse(%{"from" => "sessions", "time_field" => clock})
    end

    assert {:error, _} = Spec.parse(%{"from" => "sessions", "offset" => 10_001})
    assert {:error, _} = Tools.validate("get_work_summary", %{})
  end

  test "offset pages are disjoint and stay in scope", %{opts: opts} do
    base = %{
      "from" => "turns",
      "time_range" => %{"last" => "7d"},
      "order_by" => [%{"id" => "asc"}],
      "limit" => 1
    }

    assert {:ok, first} = Query.run(base, opts.scope, now: opts.now)
    assert {:ok, second} = Query.run(Map.put(base, "offset", 1), opts.scope, now: opts.now)
    refute hd(first.rows)["id"] == hd(second.rows)["id"]
    assert Enum.all?(first.rows ++ second.rows, &(&1["project"] == "ixq-alpha"))
  end
end
