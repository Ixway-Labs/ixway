defmodule IxwayWeb.DrillTest do
  @moduledoc """
  `IxwayWeb.Drill` is pure and total: every target has one address, a
  missing anchor is `nil` rather than a raise, and a drill carries exactly
  the window and the origin — decoded back by the same codec the target
  page reads.
  """

  use ExUnit.Case, async: true

  alias Ixway.Query.Filter
  alias IxwayWeb.{Drill, Filters}
  alias Plug.Conn.Query

  @session "0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b"
  @turn "11111111-2222-3333-4444-555555555555"
  @request "66666666-7777-8888-9999-000000000000"
  @app "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  @project "ffffffff-0000-1111-2222-333333333333"

  describe "entities" do
    test "a session, and the turn address the merged timeline reads" do
      assert Drill.to({:session, @session}) == "/sessions/#{@session}"

      assert Drill.to({:session, @session, turn: @turn}) ==
               "/sessions/#{@session}?turn=#{@turn}&view=timeline#turn-insight-#{@turn}"

      # A call is pinned as well as anchored: the fragment scrolls to the row
      # the browser can already see, and `?call=` is what makes the row exist
      # — it pages the tool-call table to it and opens its detail.
      assert Drill.to({:session, @session, call: "call_1"}) ==
               "/sessions/#{@session}?call=call_1&view=timeline#tool-call-call_1"

      # Both together: the composition drill lands on the turn the call sat
      # in, with the call's own detail open. The call wins the fragment —
      # the reader asked about the call, not the turn around it.
      assert Drill.to({:session, @session, turn: @turn, call: "call_1"}) ==
               "/sessions/#{@session}?call=call_1&turn=#{@turn}&view=timeline#tool-call-call_1"

      assert Drill.to({:session, @session, view: "billed"}) ==
               "/sessions/#{@session}?view=billed"
    end

    test "a request, an application, a run, a backend and a tool" do
      assert Drill.to({:request, @request}) == "/requests/#{@request}"

      assert Drill.to({:application, @app, @project}) ==
               "/applications/#{@app}/runs?project=#{@project}"

      assert Drill.to({:run, @app, "4bf92f3577b34da6", @project}) ==
               "/applications/#{@app}/runs/4bf92f3577b34da6?project=#{@project}"

      assert Drill.to({:backend, "retired-drill-backend"}) ==
               "/requests?backend=retired-drill-backend"

      assert Drill.to({:tool, "Bash"}) == "/agents/composition?tool=Bash"
    end

    test "a shaping family is its row on the savings statement, carrying the window" do
      assert Drill.to({:shaping_family, "json_array"}) ==
               "/savings?family=json_array#shaping-family-json_array"

      assert Drill.to({:shaping_family, "json_array"}, %{window: :month, via: :settings}) ==
               "/savings?family=json_array&via=settings&window=month#shaping-family-json_array"

      assert Drill.to({:shaping_family, nil}) == nil
    end

    test "an efficiency issue opens in place on the findings page" do
      assert Drill.to({:issue, "i1"}, %{via: :my_findings}) ==
               "/efficiency?issue=i1&via=my_findings"
    end

    test "a finding opens on its own page" do
      assert Drill.to({:finding, "f1"}, %{via: :efficiency}) == "/efficiency/f1?via=efficiency"
    end

    test "a missing anchor is nil, never a raise" do
      assert Drill.to({:session, nil}) == nil
      assert Drill.to({:session, nil, turn: @turn}) == nil
      assert Drill.to({:request, nil}) == nil
      assert Drill.to({:application, @app, nil}) == nil
      assert Drill.to({:run, @app, nil, @project}) == nil
      assert Drill.to({:backend, nil}) == nil
      assert Drill.to({:tool, nil}) == nil
      assert Drill.to({:no_such_entity, "x"}) == nil
    end

    test "the origin rides along, before the fragment, and only when it is a nav id" do
      assert Drill.to({:request, @request}, %{via: :insights}) ==
               "/requests/#{@request}?via=insights"

      assert Drill.to({:session, @session, turn: @turn}, %{via: :insights}) ==
               "/sessions/#{@session}?turn=#{@turn}&via=insights&view=timeline#turn-insight-#{@turn}"

      assert Drill.to({:request, @request}, %{via: :evil}) == "/requests/#{@request}"
      assert Drill.to({:request, @request}, %{via: nil}) == "/requests/#{@request}"
    end

    test "a batch of drills carries the same validated origin and anchors" do
      targets = [{:request, @request}, {:session, @session, turn: @turn}, {:session, nil}]

      for via <- [:my_sessions, :evil, nil] do
        ctx = %{via: via}
        assert Enum.map(targets, Drill.linker(ctx)) == Enum.map(targets, &Drill.to(&1, ctx))
      end
    end

    test "a unit or a person is a level of the Workforce page, carrying the window" do
      unit = Ecto.UUID.generate()
      person = Ecto.UUID.generate()

      assert Drill.to({:org_unit, unit}, %{window: :month, via: :settings}) ==
               "/workforce?org_unit=#{unit}&via=settings&window=month"

      assert Drill.to({:principal, person}, %{via: :spend}) ==
               "/workforce?principal=#{person}&via=spend"

      assert Drill.to({:principal, "unattributed"}, %{}) == "/workforce?principal=unattributed"
    end

    test "a tool drill carries the window, because composition reads one" do
      assert Drill.to({:tool, "Bash"}, %{window: :month}) ==
               "/agents/composition?tool=Bash&window=month"

      # A component listed under one session costs what it costs *there*, so
      # the drill carries the session and the bucket the reader clicked in.
      assert Drill.to({:tool, "Bash", session: "s-1", bucket: "tool_defs"}, %{window: :all}) ==
               "/agents/composition?tool=Bash&bucket=tool_defs&session=s-1&window=all"

      # Absent narrowing degrades to the unscoped form, not to a broken one.
      assert Drill.to({:tool, "Bash", session: nil, bucket: nil}, %{window: :all}) ==
               "/agents/composition?tool=Bash&window=all"

      # The wire name of an MCP tool survives encoding.
      assert Drill.to({:tool, "mcp__claude_ai_Gmail__get_message"}, %{}) ==
               "/agents/composition?tool=mcp__claude_ai_Gmail__get_message"

      assert Drill.to({:tool, "Bash"}, %{window: :no_such_window}) ==
               "/agents/composition?tool=Bash"
    end
  end

  describe "scopes" do
    test "a list drill may name the order it opens in, and only a column the list sorts by" do
      filter = Filter.put(Filter.new(:sessions), {:key, :eq, "k"})

      assert Drill.to({:sessions, filter}, %{via: :spend, sort: {:cost_usd, :desc}}) ==
               "/sessions?key=k&via=spend&dir=desc&sort=cost_usd"

      # A column the list does not sort by, a bad direction, or a page that
      # reads no order from its URL: the drill is the plain scope.
      plain = Drill.to({:sessions, filter}, %{via: :spend})
      assert Drill.to({:sessions, filter}, %{via: :spend, sort: {:secret, :desc}}) == plain
      assert Drill.to({:sessions, filter}, %{via: :spend, sort: {:cost_usd, :up}}) == plain

      assert Drill.to({:waste, Filter.new(:requests)}, %{sort: {:cost_usd, :desc}}) ==
               Drill.to({:waste, Filter.new(:requests)}, %{})
    end

    test "a filtered dashboard is the codec's spelling of the filter" do
      filter = Filter.new(:requests) |> Filter.put({:model, :eq, "qwen3-32b"})

      assert Drill.to({:requests, filter}, %{via: :spend}) ==
               "/requests?model=qwen3-32b&via=spend"
    end

    test "round-trips through the codec the target page reads" do
      filter =
        Filter.new(:requests)
        |> Filter.put({:backend, :in, ["alpha", "beta"]})
        |> Filter.put({:unpriced, :eq, true})

      path = Drill.to({:requests, filter}, %{window: :week, via: :spend})
      [_path, query] = String.split(path, "?", parts: 2)
      params = Query.decode(query)

      parsed = Filters.parse(params, [:window, :backend, :unpriced, :cost_usd], entity: :requests)

      assert parsed.time_range == %{window: :week, from: nil, to: nil}
      assert Enum.sort(Filter.clauses(parsed)) == Enum.sort(Filter.clauses(filter))
      assert parsed.invalid == []
      assert Filters.via(params) == :spend
    end

    test "the window is merged only when the filter names none" do
      filter = Filter.new(:sessions) |> Filter.put({:archetype, :eq, "build_out"})

      assert Drill.to({:sessions, filter}, %{window: :day}) ==
               "/sessions?archetype=build_out&window=day"

      windowed = %{filter | time_range: %{window: :month, from: nil, to: nil}}

      assert Drill.to({:sessions, windowed}, %{window: :day}) ==
               "/sessions?archetype=build_out&window=month"
    end

    test "an absolute range from a chart mark is carried as from/to" do
      from = ~U[2026-08-27 10:00:00Z]
      to = ~U[2026-08-27 11:00:00Z]

      assert Drill.to({:requests, Filter.new(:requests)}, %{window: %{from: from, to: to}}) ==
               "/requests?from=2026-08-27T10%3A00%3A00Z&to=2026-08-27T11%3A00%3A00Z"
    end

    test "a list drilled from a Personal origin stays in Personal when it can say the same" do
      filter = Filter.new(:requests) |> Filter.put({:session, :eq, @session})

      assert "/me/requests?" <> _ = Drill.to({:requests, filter}, %{via: :my_sessions})
      assert "/requests?" <> _ = Drill.to({:requests, filter}, %{via: :sessions})

      keyed = Filter.put(filter, {:key, :eq, "k1"})
      assert "/requests?" <> _ = Drill.to({:requests, keyed}, %{via: :my_sessions})
    end

    test "a view that is not a nav id has no address" do
      assert Drill.to({:no_such_view, Filter.new(:requests)}) == nil
    end

    # Each dimension listed below: what a drill writes for one, the
    # target page reads back as the same clause, on every windowed target.
    test "each listed drill dimension round-trips to every query-backed dashboard" do
      person = Ecto.UUID.generate()

      requests =
        Filter.new(:requests)
        |> Filter.put({:org_unit, :eq, Ecto.UUID.generate()})
        |> Filter.put({:principal, :eq, person})
        |> Filter.put({:key, :eq, "claude-code"})
        |> Filter.put({:request_class, :nin, ["ixway_extraction"]})
        |> Filter.put({:routing_outcome, :eq, "diverted"})
        |> Filter.put({:bucket, :in, ["tool_defs", "tool_results"]})
        |> Filter.put({:cache_miss_class, :eq, "ttl_expiry"})
        |> Filter.put({:chain, :eq, "c1"})

      dims =
        [:window, :org_unit, :principal, :key, :request_class, :routing_outcome, :bucket] ++
          [:cache_miss_class, :chain]

      for view <- [:requests, :composition, :routing, :waste, :savings, :debt] do
        path = Drill.to({view, requests}, %{window: :month, via: :spend})
        [_path, query] = String.split(path, "?", parts: 2)
        params = Query.decode(query)

        parsed = Filters.parse(params, dims, entity: :requests)
        assert parsed.invalid == [], "#{view}: #{inspect(parsed.invalid)}"
        assert Enum.sort(Filter.clauses(parsed)) == Enum.sort(Filter.clauses(requests))
        assert parsed.time_range == %{window: :month, from: nil, to: nil}
        assert Filters.via(params) == :spend
      end

      sessions =
        Filter.new(:sessions)
        |> Filter.put({:principal, :eq, person})
        |> Filter.put({:activity, :eq, "implement"})
        |> Filter.put({:domain, :eq, "software"})
        |> Filter.put({:keyword, :eq, "login"})
        |> Filter.put({:tool, :eq, "Bash"})
        |> Filter.put({:kind, :eq, "commit"})
        |> Filter.put({:cluster, :eq, 3})
        |> Filter.put({:recurrence, :eq, "ab12cd"})

      path = Drill.to({:sessions, sessions}, %{window: :day})
      [_path, query] = String.split(path, "?", parts: 2)

      parsed =
        Filters.parse(
          Query.decode(query),
          [
            :window,
            :principal,
            :activity,
            :domain,
            :keyword,
            :tool,
            :kind,
            :cluster,
            :recurrence
          ],
          entity: :sessions
        )

      assert parsed.invalid == []
      assert Enum.sort(Filter.clauses(parsed)) == Enum.sort(Filter.clauses(sessions))
    end
  end
end
