defmodule IxwayWeb.FiltersTest do
  @moduledoc """
  The URL codec: every spelling the pages have ever used still parses, every
  clause round-trips, defaults are visible and removable, and nothing a URL
  can carry is dropped without a trace.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.Taxonomy
  alias Ixway.Observe.Output
  alias Ixway.Query.{Filter, Model}
  alias IxwayWeb.Filters
  alias Plug.Conn.Query

  @dims [
    :window,
    :status,
    :backend,
    :key,
    :model,
    :request_class,
    :user,
    :asserted_session_id,
    :unpriced,
    :cost_usd
  ]
  @opts [entity: :requests, default_window: :week]

  defp parse(params, dims \\ @dims, opts \\ @opts), do: Filters.parse(params, dims, opts)

  test "work-context unknown selectors round-trip and carry across dashboard tabs" do
    dims = [:work_project, :work_repository, :work_workspace]

    filter =
      Filters.parse(
        %{
          "work_project" => "__ixway_unknown_context__",
          "work_repository" => "github.com/team/app"
        },
        dims,
        @opts
      )

    assert filter.invalid == []
    assert {:work_project, :exists, false} in Filter.clauses(filter)
    encoded = Filters.encode(filter, @opts)
    assert encoded["not"]["work_project"] == "*"
    form = Filters.control_params(filter, @opts)
    assert form["work_project"] == "__ixway_unknown_context__"
    refute Map.has_key?(form, "not")
    assert Filter.clauses(Filters.parse(form, dims, @opts)) == Filter.clauses(filter)

    for entity <- [:requests, :sessions, :turns, :outputs, :runs] do
      carried = Filters.carry(filter, {dims, [entity: entity]}, @opts)
      assert Enum.sort(Filter.clauses(carried)) == Enum.sort(Filter.clauses(filter))
    end
  end

  describe "parse/3 — the spellings that already exist" do
    test "status, backend_id[], session_id and the cost trio still resolve" do
      filter =
        parse(%{
          "status" => "ok",
          "backend_id" => ["alpha", "beta"],
          "session_id" => "s1",
          "cost" => "priced",
          "cost_min" => "1",
          "cost_max" => "2.5"
        })

      assert filter.invalid == []

      assert Enum.sort(Filter.clauses(filter)) ==
               Enum.sort([
                 {:status, :eq, "ok"},
                 {:backend, :in, ["alpha", "beta"]},
                 {:asserted_session_id, :eq, "s1"},
                 {:unpriced, :eq, false},
                 {:cost_usd, :between, {Decimal.new("1"), Decimal.new("2.5")}}
               ])
    end

    test "leaving range mode discards its previous form values" do
      bounds = %{"cost_min" => "1", "cost_max" => "2"}
      unpriced = Filters.to_params(Map.put(bounds, "cost", "unpriced"), @dims, @opts)
      assert unpriced["cost"] == "unpriced"
      refute Map.has_key?(unpriced, "cost_min")
      refute Map.has_key?(unpriced, "cost_max")

      cleared =
        Filters.to_params(Map.merge(bounds, %{"cost" => "", "_target" => ["cost"]}), @dims, @opts)

      refute Map.has_key?(cleared, "cost_min")
      refute Map.has_key?(cleared, "cost_max")
    end

    test "cost=unpriced is a value, and a lone bound is one-sided" do
      assert Filter.clauses(parse(%{"cost" => "unpriced"})) == [{:unpriced, :eq, true}]

      assert Filter.clauses(parse(%{"cost" => "priced", "cost_min" => "0"})) ==
               [{:unpriced, :eq, false}, {:cost_usd, :gte, Decimal.new("0")}]
    end

    test "a half-typed bound is not a bound, and says so" do
      filter = parse(%{"cost" => "priced", "cost_min" => "."})

      assert Filter.clauses(filter) == [{:unpriced, :eq, false}]
      assert [%{param: "cost_min", raw: ".", reason: :invalid_value}] = filter.invalid
    end

    test "blank values and empty lists are no constraint" do
      filter = parse(%{"status" => "", "backend_id" => [""], "cost" => "", "session_id" => ""})

      assert Filter.clauses(filter) == []
      assert filter.invalid == []
    end
  end

  describe "parse/3 — the new spellings" do
    test "canonical names, negation, any-of, exists and text ops" do
      filter =
        parse(%{
          "backend" => ["alpha"],
          "class" => "main",
          "not" => %{"model" => ["a", "b"], "status" => "ok", "user" => "*"},
          "key" => "claude*",
          "model" => "~opus"
        })

      assert filter.invalid == []

      assert Enum.sort(Filter.clauses(filter)) ==
               Enum.sort([
                 {:backend, :in, ["alpha"]},
                 {:request_class, :eq, "main"},
                 {:model, :nin, ["a", "b"]},
                 {:status, :neq, "ok"},
                 {:user, :exists, false},
                 {:key, :starts_with, "claude"},
                 {:model, :contains, "opus"}
               ])
    end

    test "a prose field reads a bare value as contains" do
      filter = parse(%{"purpose" => "login"}, [:purpose], entity: :sessions)
      assert Filter.clauses(filter) == [{:purpose, :contains, "login"}]
    end

    test "window presets and absolute ranges" do
      assert parse(%{"window" => "day"}).time_range == %{window: :day, from: nil, to: nil}
      assert parse(%{"window" => "all"}).time_range == %{window: :all, from: nil, to: nil}

      absolute = parse(%{"from" => "2026-08-27T00:00:00Z", "to" => "2026-08-27T06:00"})

      assert absolute.time_range == %{
               window: nil,
               from: ~U[2026-08-27 00:00:00Z],
               to: ~U[2026-08-27 06:00:00Z]
             }
    end

    test "the default window applies only when the page reads one and the URL is silent" do
      assert parse(%{}).time_range == %{window: :week, from: nil, to: nil}
      assert parse(%{}, [:status], entity: :requests).time_range == nil
      assert parse(%{}, @dims, entity: :requests).time_range == nil
    end

    test "via is read as a nav id and never as a filter" do
      assert Filters.via(%{"via" => "insights"}) == :insights
      assert Filters.via(%{"via" => "https://evil"}) == nil
      assert Filters.via(%{}) == nil
      assert parse(%{"via" => "insights"}).invalid == []
    end
  end

  # The Cost pages converge on one window set, and
  # the calendar months the codec already spoke are offered on it.
  describe "the Cost pages' window presets" do
    test "one set, with the calendar months, and nothing the query surface refuses" do
      assert Filters.cost_presets() == [:day, :week, :month, :this_month, :last_month, :quarter]
      refute :year in Filters.cost_presets()
      refute :all in Filters.cost_presets()
      assert Filters.preset_label(:this_month) == "This month"
      assert Filters.preset_label(:last_month) == "Last month"
    end

    test "this month and last month parse from the URL and resolve to UTC month bounds" do
      now = ~U[2026-09-25 13:45:00Z]

      this_month = Filters.parse(%{"window" => "this_month"}, [:window], entity: :requests)
      assert this_month.time_range == %{window: :this_month, from: nil, to: nil}
      assert this_month.invalid == []
      assert Filter.time_bounds(this_month, now) == {~U[2026-09-01 00:00:00Z], nil}
      assert Filters.window_label(this_month) == "this month"

      last_month = Filters.parse(%{"window" => "last_month"}, [:window], entity: :requests)

      assert Filter.time_bounds(last_month, now) ==
               {~U[2026-08-01 00:00:00Z], ~U[2026-09-01 00:00:00Z]}

      # Across a year boundary, too.
      assert Filter.time_bounds(last_month, ~U[2027-01-03 09:00:00Z]) ==
               {~U[2026-12-01 00:00:00Z], ~U[2027-01-01 00:00:00Z]}

      assert Filters.encode(this_month, default_window: :week) == %{"window" => "this_month"}
    end

    test "a window a link brought is added to the picker rather than hidden" do
      year = Filters.parse(%{"window" => "year"}, [:window], entity: :requests)

      assert Filters.presets_with(Filters.cost_presets(), year) ==
               Filters.cost_presets() ++ [:year]

      month = Filters.parse(%{"window" => "month"}, [:window], entity: :requests)
      assert Filters.presets_with(Filters.cost_presets(), month) == Filters.cost_presets()

      range = Filters.parse(%{"from" => "2026-09-01T00:00:00Z"}, [:window], entity: :requests)
      assert Filters.presets_with(Filters.cost_presets(), range) == Filters.cost_presets()

      for window <- ~w(today yesterday this_week last_week)a,
          do: assert(is_binary(Filters.preset_label(window)))
    end
  end

  describe "window_short/1 — the scope line's window" do
    test "a relative window is abbreviated, a calendar or absolute one keeps its phrase" do
      short = &Filters.window_short(Filters.parse(&1, [:window], entity: :requests))

      assert short.(%{"window" => "week"}) == "7d"
      assert short.(%{"window" => "day"}) == "24h"
      assert short.(%{"window" => "this_month"}) == "this month"
      assert short.(%{"from" => "2026-10-01T00:00:00Z"}) =~ "since"
    end

    test "every window the codec reads has a short label, and none says all time" do
      short = &Filters.window_short(Filters.parse(&1, [:window], entity: :requests))

      expected = %{
        hour: "1h",
        day: "24h",
        week: "7d",
        month: "30d",
        quarter: "90d",
        year: "1y",
        all: "All",
        today: "today",
        yesterday: "yesterday",
        this_week: "this week",
        last_week: "last week",
        this_month: "this month",
        last_month: "last month"
      }

      assert Map.keys(expected) |> Enum.sort() == Enum.sort(Filter.windows())

      for {window, label} <- expected do
        assert short.(%{"window" => Atom.to_string(window)}) == label
        refute label =~ "all time"
      end
    end

    test "an absolute range is its bounds, or its month when it is exactly one" do
      short = &Filters.window_short(Filters.parse(&1, [:window], entity: :requests))

      assert short.(%{"from" => "2026-11-01T00:00:00Z", "to" => "2026-12-01T00:00:00Z"}) ==
               "Nov 2026"

      assert short.(%{"from" => "2026-12-01T00:00:00Z", "to" => "2027-01-01T00:00:00Z"}) ==
               "Dec 2026"

      assert short.(%{"from" => "2026-11-03T05:00:00Z", "to" => "2026-11-04T00:00:00Z"}) ==
               "Nov 3, 05:00 – Nov 4, 00:00 UTC"

      assert short.(%{"from" => "2026-11-03T05:00:00Z"}) == "since Nov 3, 05:00 UTC"
      assert short.(%{"to" => "2026-11-04T00:00:00Z"}) == "before Nov 4, 00:00 UTC"
      assert Filters.window_short(Filters.parse(%{}, [:status], entity: :requests)) == ""
    end
  end

  describe "the per-space preset sets" do
    test "each space has its set; the older sets stay as they were" do
      assert Filters.gateway_presets() == [:hour, :day, :week]
      assert Filters.org_presets() == [:day, :week, :month]
      assert Filters.money_presets() == [:week, :month, :calendar_month]
      assert Filters.list_presets() == [:hour, :day, :week, :month]
      assert Filters.preset_label(:calendar_month) == "Month"

      assert Filters.presets() == [:hour, :day, :week, :month, :quarter, :year, :all]
      assert Filters.cost_presets() == [:day, :week, :month, :this_month, :last_month, :quarter]
    end

    # A saved view, bookmark or drill made before the sets narrowed still
    # opens on its own window, and the picker shows it checked.
    test "a window outside a page's set still parses, round-trips and is offered" do
      opts = [entity: :requests, default_window: :week]

      for {raw, window, presets} <- [
            {"quarter", :quarter, Filters.org_presets()},
            {"all", :all, Filters.list_presets()},
            {"hour", :hour, Filters.org_presets()},
            {"this_month", :this_month, Filters.money_presets()},
            {"last_month", :last_month, Filters.money_presets()},
            {"year", :year, Filters.gateway_presets()}
          ] do
        filter = Filters.parse(%{"window" => raw}, [:window], opts)

        assert filter.time_range == %{window: window, from: nil, to: nil}, raw
        assert filter.invalid == [], raw
        assert Filters.encode(filter, opts) == %{"window" => raw}, raw

        assert Filters.parse(stringify(Filters.encode(filter, opts)), [:window], opts) == filter,
               raw

        assert Filters.view_params(%{"window" => raw}, [:window], opts) == %{"window" => raw}
        assert Filters.presets_with(presets, filter) == presets ++ [window], raw
      end

      week = Filters.parse(%{}, [:window], opts)
      assert Filters.presets_with(Filters.org_presets(), week) == Filters.org_presets()
    end
  end

  describe "the month choice" do
    @dims_window [:window]
    @month_opts [entity: :requests, default_window: :week]

    test "a chosen month is written as that whole UTC month and never as its own param" do
      form = %{"_target" => ["month"], "month" => "2026-02", "window" => "week"}

      assert Filters.to_params(form, @dims_window, @month_opts) == %{
               "from" => "2026-02-01T00:00:00Z",
               "to" => "2026-03-01T00:00:00Z"
             }

      december = %{"_target" => ["month"], "month" => "2026-12", "from" => "2026-11-01T00:00"}

      assert Filters.to_params(december, @dims_window, @month_opts) == %{
               "from" => "2026-12-01T00:00:00Z",
               "to" => "2027-01-01T00:00:00Z"
             }

      # Another control's change posts the month field too; it is dropped.
      other = %{"_target" => ["window"], "month" => "2026-02", "window" => "day"}
      assert Filters.to_params(other, @dims_window, @month_opts) == %{"window" => "day"}

      cleared = %{"_target" => ["month"], "month" => "", "window" => "month"}
      assert Filters.to_params(cleared, @dims_window, @month_opts) == %{"window" => "month"}

      assert Filters.parse(%{"month" => "2026-02"}, @dims_window, @month_opts).invalid == []
    end

    test "the written month is a calendar month the picker shows again" do
      params =
        Filters.to_params(
          %{"_target" => ["month"], "month" => "2026-10"},
          @dims_window,
          @month_opts
        )

      filter = Filters.parse(params, @dims_window, @month_opts)
      now = ~U[2026-12-11 09:00:00Z]

      assert Filters.calendar_month?(filter.time_range)
      assert Filters.picker_month(filter, now) == "2026-10"
      assert Filters.window_short(filter) == "Oct 2026"
      assert Filters.window_label(filter) == "in Oct 2026"
    end

    test "older calendar-month links show their month; other windows leave the field empty" do
      now = ~U[2026-01-11 09:00:00Z]
      month = &Filters.picker_month(Filters.parse(&1, @dims_window, @month_opts), now)

      assert month.(%{"window" => "this_month"}) == "2026-01"
      assert month.(%{"window" => "last_month"}) == "2025-12"
      assert month.(%{"window" => "month"}) == nil
      assert month.(%{}) == nil
      assert month.(%{"from" => "2026-01-02T00:00:00Z", "to" => "2026-01-05T00:00:00Z"}) == nil
    end
  end

  describe "period_bounds/2 and filtered?/2" do
    test "a window and the equally long period before it" do
      now = ~U[2026-12-11 12:00:00Z]
      week = Filters.parse(%{}, [:window], entity: :requests, default_window: :week)

      assert Filters.period_bounds(week, now) == %{
               from: ~U[2026-12-04 12:00:00Z],
               to: now,
               prev_from: ~U[2026-11-27 12:00:00Z]
             }

      range =
        Filters.parse(
          %{"from" => "2026-11-01T00:00:00Z", "to" => "2026-11-11T00:00:00Z"},
          [:window],
          entity: :requests
        )

      assert Filters.period_bounds(range, now) == %{
               from: ~U[2026-11-01 00:00:00Z],
               to: ~U[2026-11-11 00:00:00Z],
               prev_from: ~U[2026-10-22 00:00:00Z]
             }

      all = Filters.parse(%{"window" => "all"}, [:window], entity: :requests)
      assert %{from: epoch, to: ^now, prev_from: epoch} = Filters.period_bounds(all, now)
    end

    test "only a clause past the page's defaults is filtered; the window is not" do
      opts = [entity: :requests, default_window: :week, defaults: [{:request_class, :nin, ["x"]}]]
      dims = [:window, :request_class, :status]

      refute Filters.filtered?(Filters.parse(%{"window" => "day"}, dims, opts), opts)
      assert Filters.filtered?(Filters.parse(%{"status" => "ok"}, dims, opts), opts)
      assert Filters.filtered?(Filters.parse(%{"not" => %{"class" => ""}}, dims, opts), opts)
    end
  end

  describe "parse/3 — R5, never dropped silently" do
    test "an unknown param, a field not on the page, and a bad window each become an ignored entry" do
      filter = parse(%{"colour" => "red", "dialect" => "anthropic", "window" => "fortnight"})

      assert Filter.clauses(filter) == []

      assert Enum.sort_by(filter.invalid, & &1.param) == [
               %{param: "colour", raw: "red", reason: :unknown_dimension},
               %{param: "dialect", raw: "anthropic", reason: :not_on_this_page},
               %{param: "window", raw: "fortnight", reason: :unknown_window}
             ]

      # A bad window falls back to the default rather than to nothing.
      assert filter.time_range == %{window: :week, from: nil, to: nil}
    end

    test "never raises on hostile shapes" do
      for params <- [
            %{"not" => "x"},
            %{"not" => %{"status" => %{"nested" => 1}}},
            %{"status" => %{"a" => "b"}},
            %{"cost" => "free"},
            %{"cost_min" => ["1"]},
            %{"status_min" => "1"},
            %{"from" => "yesterday"},
            %{"backend" => [%{}]}
          ] do
        filter = parse(params)
        assert %Filter{} = filter
        assert filter.invalid != [], "#{inspect(params)} vanished"
      end
    end

    # A session's request table has no window control — the session is its
    # own span — and a range it cannot draw must not narrow it unseen.
    test "a page without a window reports a time range as ignored and applies none" do
      filter =
        parse(
          %{"window" => "hour", "from" => "2026-08-01T00:00:00Z", "status" => "ok"},
          [:status],
          entity: :requests
        )

      assert filter.time_range == nil
      assert Filter.clauses(filter) == [{:status, :eq, "ok"}]

      assert Enum.sort_by(filter.invalid, & &1.param) == [
               %{param: "from", raw: "2026-08-01T00:00:00Z", reason: :not_on_this_page},
               %{param: "window", raw: "hour", reason: :not_on_this_page}
             ]

      # Nothing to report when the link carried no range, blank or absent.
      assert parse(%{"window" => ""}, [:status], entity: :requests).invalid == []

      # And a page that does draw a window still reads one.
      assert parse(%{"window" => "hour"}).time_range == %{window: :hour, from: nil, to: nil}
    end

    test "a dim the entity does not declare is a page bug and raises" do
      assert_raise ArgumentError, ~r/no field :colour/, fn ->
        parse(%{}, [:colour], entity: :requests)
      end
    end
  end

  describe "encode/2 and link/3" do
    test "round-trips every conjunctive clause and omits the default window" do
      filter =
        Filter.new(:requests)
        |> Filter.put({:status, :eq, "ok"})
        |> Filter.put({:backend, :in, ["alpha", "beta"]})
        |> Filter.put({:request_class, :nin, ["ixway_extraction"]})
        |> Filter.put({:model, :neq, "x"})
        |> Filter.put({:unpriced, :eq, false})
        |> Filter.put({:cost_usd, :between, {Decimal.new("1"), Decimal.new("2")}})
        |> Filter.put({:key, :starts_with, "cl"})
        |> Filter.put({:user, :exists, true})
        |> Map.put(:time_range, %{window: :week, from: nil, to: nil})

      params = Filters.encode(filter, @opts)
      refute Map.has_key?(params, "window")

      reparsed = params |> stringify() |> parse()

      assert Enum.sort(Filter.clauses(reparsed)) == Enum.sort(Filter.clauses(filter))
      assert reparsed.time_range == filter.time_range
      assert reparsed.invalid == []
    end

    test "a non-default window and an absolute range encode" do
      day = %{Filter.new(:requests) | time_range: %{window: :day, from: nil, to: nil}}
      assert Filters.encode(day, @opts) == %{"window" => "day"}

      absolute = %{
        Filter.new(:requests)
        | time_range: %{window: nil, from: ~U[2026-08-27 00:00:00Z], to: nil}
      }

      assert Filters.encode(absolute, @opts) == %{"from" => "2026-08-27T00:00:00Z"}
    end

    test "link/3 builds a path, carries via, and drops an unknown via" do
      filter = Filter.new(:sessions) |> Filter.put({:archetype, :eq, "debug_loop"})

      assert Filters.link("/sessions", filter, via: :insights) ==
               "/sessions?archetype=debug_loop&via=insights"

      assert Filters.link("/sessions", filter, via: :nowhere) == "/sessions?archetype=debug_loop"
      assert Filters.link("/sessions", Filter.new(:sessions)) == "/sessions"
    end

    test "the old cost spelling is what the codec writes back" do
      filter = Filter.new(:requests) |> Filter.put({:unpriced, :eq, true})
      assert Filters.encode(filter, @opts) == %{"cost" => "unpriced"}
    end

    # The drill dimensions: every one a drill can emit must come back as
    # the clause it left as, on the entity that declares it.
    test "the org, turn-grain, routing and composition dimensions round-trip" do
      unit = Ecto.UUID.generate()
      person = Ecto.UUID.generate()

      requests =
        Filter.new(:requests)
        |> Filter.put({:org_unit, :eq, unit})
        |> Filter.put({:principal, :in, [person, "unattributed"]})
        |> Filter.put({:chain, :eq, "chain-1"})
        |> Filter.put({:prefix_parent, :eq, Ecto.UUID.generate()})
        |> Filter.put({:routing_outcome, :in, ["diverted", "relayed"]})
        |> Filter.put({:bucket, :neq, "tool_results"})
        |> Filter.put({:session, :eq, Ecto.UUID.generate()})

      request_dims = [
        :org_unit,
        :principal,
        :chain,
        :prefix_parent,
        :routing_outcome,
        :bucket,
        :session
      ]

      params = Filters.encode(requests, entity: :requests)
      assert params["outcome"] == ["diverted", "relayed"]
      assert params["org_unit"] == unit

      reparsed = params |> stringify() |> Filters.parse(request_dims, entity: :requests)
      assert reparsed.invalid == []
      assert Enum.sort(Filter.clauses(reparsed)) == Enum.sort(Filter.clauses(requests))

      sessions =
        Filter.new(:sessions)
        |> Filter.put({:activity, :eq, "implement"})
        |> Filter.put({:domain, :in, ["software", "data"]})
        |> Filter.put({:keyword, :contains, "login"})
        |> Filter.put({:tool, :eq, "Bash"})
        |> Filter.put({:kind, :nin, ["commit"]})
        |> Filter.put({:cluster, :eq, 7})
        |> Filter.put({:recurrence, :eq, "ab12"})
        |> Filter.put({:principal, :eq, person})

      session_dims = [
        :activity,
        :domain,
        :keyword,
        :tool,
        :kind,
        :cluster,
        :recurrence,
        :principal
      ]

      params = Filters.encode(sessions, entity: :sessions)

      reparsed = params |> stringify() |> Filters.parse(session_dims, entity: :sessions)
      assert reparsed.invalid == []
      assert Enum.sort(Filter.clauses(reparsed)) == Enum.sort(Filter.clauses(sessions))
    end

    # `outcome` is the routing outcome on requests and the session's
    # labeled outcome on sessions: one spelling, resolved by entity.
    test "outcome spells the routing outcome on requests and the session outcome on sessions" do
      assert Filter.clauses(
               Filters.parse(%{"outcome" => "diverted"}, [:routing_outcome], entity: :requests)
             ) ==
               [{:routing_outcome, :eq, "diverted"}]

      assert Filter.clauses(
               Filters.parse(%{"outcome" => "blocked"}, [:outcome], entity: :sessions)
             ) ==
               [{:outcome, :eq, "blocked"}]
    end

    # Requests declare two fields `outcome` spells: how the request ended
    # (`/requests`) and, as `routing_outcome`'s short name, how a routing
    # attempt ended (`/routing`). Each page reads the one it lists.
    test "on requests, outcome is the field the page lists under it" do
      ledger = Filters.parse(%{"outcome" => ["refused"]}, [:outcome], entity: :requests)
      assert Filter.clauses(ledger) == [{:outcome, :in, ["refused"]}]
      assert ledger.invalid == []

      routing = Filters.parse(%{"outcome" => "diverted"}, [:routing_outcome], entity: :requests)
      assert Filter.clauses(routing) == [{:routing_outcome, :eq, "diverted"}]

      negated = Filters.parse(%{"not" => %{"outcome" => "ok"}}, [:outcome], entity: :requests)
      assert Filter.clauses(negated) == [{:outcome, :neq, "ok"}]

      # Written back as it was read, so a drill lands on the same clause.
      assert Filters.encode(ledger, entity: :requests) == %{"outcome" => ["refused"]}

      # A page listing neither still names the param as a real field it
      # does not offer, rather than as nothing.
      elsewhere = Filters.parse(%{"outcome" => "refused"}, [:status], entity: :requests)
      assert Filter.clauses(elsewhere) == []
      assert [%{param: "outcome", reason: :not_on_this_page}] = elsewhere.invalid
    end

    test "a page listing two fields one URL name spells is a page bug and raises" do
      assert_raise ArgumentError, ~r/spelled "outcome"/, fn ->
        Filters.parse(%{}, [:outcome, :routing_outcome], entity: :requests)
      end
    end
  end

  describe "the ledger's own spellings" do
    test "errors_only=true is status != ok, and blank is nothing" do
      assert Filter.clauses(parse(%{"errors_only" => "true"})) == [{:status, :neq, "ok"}]
      assert Filter.clauses(parse(%{"errors_only" => ""})) == []
      assert parse(%{"errors_only" => "false"}).invalid == []

      # A page without a status dimension cannot honour it, and says so.
      filter = parse(%{"errors_only" => "true"}, [:model], entity: :requests)
      assert [%{param: "errors_only", reason: :not_on_this_page}] = filter.invalid

      assert [%{param: "errors_only", reason: :invalid_value}] =
               parse(%{"errors_only" => "maybe"}).invalid
    end

    test "a page param is the page's, never an unknown dimension" do
      plain = parse(%{"tool" => "Bash"})
      assert [%{param: "tool", reason: :unknown_dimension}] = plain.invalid

      owned = parse(%{"tool" => "Bash", "model" => "x"}, @dims, @opts ++ [page_params: ["tool"]])
      assert owned.invalid == []
      assert Filter.clauses(owned) == [{:model, :eq, "x"}]
    end
  end

  describe "labelled options" do
    test "an id-valued option carries its label onto the chip, a bare one labels itself" do
      field = Model.field(:requests, :principal)
      options = [{"unattributed", "Unattributed"}, {"p-1", "Maya"}]

      assert Filters.chip_label(field, :eq, "p-1", options) == "Person: Maya"
      assert Filters.chip_label(field, :neq, "unattributed", options) == "Person ≠ Unattributed"
      assert Filters.chip_label(field, :eq, "p-9", options) == "Person: p-9"
      assert Filters.chip_label(field, :eq, "p-1") == "Person: p-1"

      assert Filters.chip_label(field, :nin, ["unattributed", "p-1"], options) ==
               "Person ≠ Unattributed, Maya"

      assert Filters.chip_label(field, :in, ["p-1", "p-9"], options) == "Person: Maya, p-9"

      assert Filters.option_label(["alpha", "beta"], "alpha") == "alpha"
      assert Filters.option_label(options, "p-1") == "Maya"
    end
  end

  describe "defaults" do
    @defaults [{:request_class, :nin, ["ixway_extraction", "ixway_classification"]}]
    @session_opts [entity: :sessions, default_window: :week, defaults: @defaults]
    @session_dims [:window, :key, :request_class, :archetype]

    test "apply when the URL is silent, as an ordinary clause" do
      filter = parse(%{}, @session_dims, @session_opts)
      assert Filter.clauses(filter) == @defaults
      refute Filters.narrowed?(filter, @session_opts)
    end

    test "yield to any mention of the dimension, including the blank marker" do
      assert Filter.clauses(parse(%{"class" => "main"}, @session_dims, @session_opts)) ==
               [{:request_class, :eq, "main"}]

      assert Filter.clauses(parse(%{"not" => %{"class" => ""}}, @session_dims, @session_opts)) ==
               []
    end

    test "removing the default chip writes the blank marker so it stays off" do
      filter = parse(%{}, @session_dims, @session_opts)

      without =
        filter
        |> Filter.without_value(:request_class, "ixway_extraction")
        |> Filter.without_value(:request_class, "ixway_classification")

      params = Filters.encode(without, @session_opts)
      assert params == %{"not" => %{"class" => ""}}

      assert Filter.clauses(parse(stringify(params), @session_dims, @session_opts)) == []

      assert Filters.narrowed?(
               parse(stringify(params), @session_dims, @session_opts),
               @session_opts
             )
    end
  end

  describe "empty_reason/2 and empty_title/3" do
    @opts [entity: :requests, default_window: :week]

    test "a clause past the defaults is a filter; the window alone is the window" do
      week = Filters.parse(%{}, [:window, :model], @opts)
      narrowed = Filters.parse(%{"model" => "m"}, [:window, :model], @opts)
      hour = Filters.parse(%{"window" => "hour"}, [:window, :model], @opts)

      assert Filters.empty_reason(week, @opts) == :window
      assert Filters.empty_reason(hour, @opts) == :window
      assert Filters.empty_reason(narrowed, @opts) == :filtered

      assert Filters.empty_title(week, @opts, "requests") == "No requests in the last seven days"
      assert Filters.empty_title(narrowed, @opts, "requests") == "No requests match these filters"
    end

    test "a default clause is not a filter" do
      filter = parse(%{}, @session_dims, @session_opts)

      assert Filters.empty_reason(filter, @session_opts) == :window

      assert Filters.empty_reason(
               parse(%{"class" => "main"}, @session_dims, @session_opts),
               @session_opts
             ) == :filtered
    end
  end

  describe "carry/3 — what a tab takes to a sibling page" do
    @spend {[:window, :key, :model, :backend, :request_class],
            [entity: :requests, default_window: :week]}
    @cache {[:window, :backend, :model, :key, :dialect],
            [entity: :requests, default_window: :week]}

    test "the time range crosses whole, and only to a page that reads one" do
      {dims, opts} = @spend

      for params <- [
            %{"window" => "this_month"},
            %{"window" => "all"},
            %{"from" => "2026-09-01T00:00:00Z", "to" => "2026-09-10T12:30:00Z"}
          ] do
        filter = parse(params, dims, opts)

        assert Filters.carry(filter, @cache).time_range == filter.time_range, inspect(params)
        assert Filters.carry(filter, {[:key], [entity: :requests]}).time_range == nil
      end
    end

    test "a clause crosses only onto a field the target lists" do
      {dims, opts} = @spend
      filter = parse(%{"key" => "alpha", "backend" => ["b1"], "class" => "subagent"}, dims, opts)

      carried = Filters.carry(filter, @cache)

      assert Enum.sort(Filter.clauses(carried)) ==
               [{:backend, :in, ["b1"]}, {:key, :eq, "alpha"}]

      assert carried.entity == :requests
      assert carried.invalid == []

      # Spelled the way the target spells its own URL: nothing it would park
      # as ignored, and its default window left out.
      assert Filters.encode(carried, default_window: :week) ==
               %{"key" => "alpha", "backend" => ["b1"]}
    end

    test "a field crosses entities only when it is the same field there" do
      kind = "commit"
      assert kind in Taxonomy.kind_names()
      assert kind in Output.kinds()

      activity = hd(Taxonomy.activity_names())
      session = Ecto.UUID.generate()
      turn = Ecto.UUID.generate()

      turns_spec = {[:window, :kind, :activity, :session, :id, :key], [entity: :turns]}
      outputs_spec = {[:window, :kind, :session, :id, :key], [entity: :outputs]}
      sessions_spec = {[:window, :kind, :activity, :key], [entity: :sessions]}

      {dims, opts} = turns_spec

      turns =
        parse(
          %{
            "kind" => kind,
            "activity" => activity,
            "session" => session,
            "id" => turn,
            "key" => "alpha"
          },
          dims,
          opts
        )

      assert turns.invalid == []

      carried_fields = fn spec ->
        turns |> Filters.carry(spec) |> Filter.clauses() |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      end

      # `kind` is a labeled product kind on turns and a produced artifact on
      # outputs — "commit" is a value of both, and means two things — and a
      # turn's `id` is not an output's.
      assert carried_fields.(outputs_spec) == [:key, :session]
      assert carried_fields.(sessions_spec) == [:activity, :key, :kind]
      # Within one entity every listed field is the same field, `id` too.
      assert carried_fields.(turns_spec) == [:activity, :id, :key, :kind, :session]
    end

    test "the origin's default chips stay behind; the reader's own clause crosses" do
      from = @session_opts
      spec = {@session_dims, @session_opts}

      at_default = parse(%{"key" => "alpha"}, @session_dims, @session_opts)
      assert @defaults -- Filter.clauses(at_default) == []

      assert Filter.clauses(Filters.carry(at_default, spec, from)) == [{:key, :eq, "alpha"}]

      chosen = parse(%{"class" => "subagent"}, @session_dims, @session_opts)

      assert Filter.clauses(Filters.carry(chosen, spec, from)) ==
               [{:request_class, :eq, "subagent"}]
    end
  end

  describe "calendar_month?/1 and calendar_month/2" do
    @now ~U[2026-09-25 13:45:00Z]

    test "last month is a calendar month, resolved at now" do
      last_month = %{window: :last_month, from: nil, to: nil}

      assert Filters.calendar_month?(last_month)
      assert Filters.calendar_month(last_month, @now) == {~D[2026-08-01], ~D[2026-08-31]}

      assert Filters.calendar_month(last_month, ~U[2027-01-03 09:00:00Z]) ==
               {~D[2026-12-01], ~D[2026-12-31]}
    end

    test "an absolute range is one when it runs midnight to midnight over one month" do
      for {from, to, month} <- [
            {~U[2026-07-01 00:00:00Z], ~U[2026-08-01 00:00:00Z],
             {~D[2026-07-01], ~D[2026-07-31]}},
            {~U[2028-02-01 00:00:00Z], ~U[2028-03-01 00:00:00Z],
             {~D[2028-02-01], ~D[2028-02-29]}},
            {~U[2026-12-01 00:00:00Z], ~U[2027-01-01 00:00:00Z], {~D[2026-12-01], ~D[2026-12-31]}}
          ] do
        range = %{window: nil, from: from, to: to}
        assert Filters.calendar_month?(range)
        assert Filters.calendar_month(range, @now) == month
      end

      # What a `datetime-local` picker posts parses to the same instants.
      typed = parse(%{"from" => "2026-07-01T00:00", "to" => "2026-08-01T00:00"})
      assert Filters.calendar_month(typed.time_range, @now) == {~D[2026-07-01], ~D[2026-07-31]}
    end

    test "anything short of an exact month is not one" do
      for range <- [
            %{window: nil, from: ~U[2026-07-01 00:00:00Z], to: ~U[2026-08-01 00:00:01Z]},
            %{window: nil, from: ~U[2026-07-01 00:00:01Z], to: ~U[2026-08-01 00:00:00Z]},
            %{window: nil, from: ~U[2026-07-02 00:00:00Z], to: ~U[2026-08-02 00:00:00Z]},
            %{window: nil, from: ~U[2026-07-01 00:00:00Z], to: ~U[2026-09-01 00:00:00Z]},
            %{window: nil, from: ~U[2026-07-01 00:00:00Z], to: nil},
            %{window: nil, from: nil, to: ~U[2026-08-01 00:00:00Z]},
            %{window: :this_month, from: nil, to: nil},
            %{window: :month, from: nil, to: nil},
            nil
          ] do
        refute Filters.calendar_month?(range), inspect(range)
        assert Filters.calendar_month(range, @now) == nil, inspect(range)
      end
    end

    test "the pure predicate agrees with the resolution for every window, whenever asked" do
      for window <- Filter.windows(),
          now <- [
            @now,
            ~U[2027-01-01 00:00:00Z],
            ~U[2024-03-01 00:00:00Z],
            ~U[2026-09-02 00:00:00Z]
          ] do
        range = %{window: window, from: nil, to: nil}

        assert Filters.calendar_month?(range) == (Filters.calendar_month(range, now) != nil),
               "#{window} at #{now}"
      end
    end
  end

  describe "view_params/3 — what a saved view keeps (ADR-0217)" do
    @defaulted [
      entity: :requests,
      default_window: :week,
      defaults: [{:request_class, :nin, ["ixway_extraction"]}],
      page_params: ["tool"]
    ]

    test "always writes the window, the page's default included" do
      assert Filters.view_params(%{}, @dims, @opts) == %{"window" => "week"}
      assert Filters.view_params(%{"window" => "month"}, @dims, @opts) == %{"window" => "month"}

      assert Filters.view_params(%{"from" => "2026-10-01T00:00:00Z"}, @dims, @opts) ==
               %{"from" => "2026-10-01T00:00:00Z"}
    end

    test "leaves a default in force out, and keeps a removed one off" do
      in_force = Filters.view_params(%{"model" => "~opus"}, @dims, @defaulted)
      assert in_force == %{"window" => "week", "model" => "~opus"}

      # The page writes its default into the URL once a filter changes; the
      # view still follows the page rather than freezing today's list.
      written = Filters.to_params(%{"model" => "~opus"}, @dims, @defaulted)
      assert written["not"]["class"] == ["ixway_extraction"]
      assert Filters.view_params(written, @dims, @defaulted) == in_force

      removed = Filters.view_params(%{"not" => %{"class" => ""}}, @dims, @defaulted)
      assert removed == %{"window" => "week", "not" => %{"class" => ""}}

      changed = Filters.view_params(%{"class" => "chat"}, @dims, @defaulted)
      assert changed == %{"window" => "week", "class" => "chat"}
    end

    test "keeps the page's own params, and drops via, sort and what the codec ignored" do
      params = %{
        "tool" => "Bash",
        "via" => "spend",
        "sort" => "cost",
        "page" => "3",
        "bogus" => "1",
        "status" => "ok"
      }

      assert Filters.view_params(params, @dims, @defaulted) ==
               %{"window" => "week", "tool" => "Bash", "status" => "ok"}
    end

    test "is pure: the same address saves the same params whatever its spelling" do
      a = Filters.view_params(%{"backend_id" => ["alpha"], "window" => "week"}, @dims, @opts)
      b = Filters.view_params(stringify(%{"backend" => ["alpha"]}), @dims, @opts)
      assert a == b
    end
  end

  describe "to_params/3" do
    test "reads the form and lets _target settle preset against absolute" do
      form = %{
        "_target" => ["window"],
        "window" => "day",
        "from" => "2026-08-27T00:00",
        "status" => "ok",
        "backend" => ["alpha"]
      }

      assert Filters.to_params(form, @dims, @opts) == %{
               "window" => "day",
               "status" => "ok",
               "backend" => ["alpha"]
             }

      typed = %{"_target" => ["from"], "window" => "day", "from" => "2026-08-27T00:00"}
      assert Filters.to_params(typed, @dims, @opts) == %{"from" => "2026-08-27T00:00:00Z"}
    end
  end

  describe "labels" do
    test "window phrases and chip text" do
      assert Filters.window_label(parse(%{})) == "in the last seven days"
      assert Filters.window_label(parse(%{"window" => "all"})) == "over all time"

      assert Filters.window_label(parse(%{"from" => "2026-08-27T00:00:00Z"})) ==
               "since 2026-08-27 00:00 UTC"

      field = Model.field(:requests, :request_class)
      assert Filters.chip_label(field, :neq, "ixway_extraction") == "Class ≠ ixway_extraction"
      assert Filters.chip_label(field, :eq, "main") == "Class: main"
    end
  end

  # Plug hands a LiveView string keys and string values; the encoder's map
  # already has them, but the round-trip is worth stating.
  defp stringify(params), do: params |> Query.encode() |> Query.decode()
end
