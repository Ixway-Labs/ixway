defmodule Ixway.Query.FilterTest do
  @moduledoc """
  The filter tree's contract: parsing never raises and never drops silently,
  composition keeps the conjunctive subset flat, and the in-memory mirror
  follows SQL's null semantics while staying honest about fields a row does
  not carry.
  """

  use ExUnit.Case, async: true

  alias Ixway.Query.Filter

  describe "parse/2" do
    test "reads a conjunction of typed leaves and a relative window" do
      filter =
        Filter.parse(
          %{
            "time_range" => %{"window" => "week"},
            "where" => %{
              "and" => [
                %{"model" => %{"in" => ["a", "b"]}},
                %{"cost_usd" => %{"gte" => "1.5"}},
                %{"not" => %{"request_class" => %{"eq" => "ixway_extraction"}}}
              ]
            }
          },
          entity: :requests
        )

      assert filter.entity == :requests
      assert filter.time_range == %{window: :week, from: nil, to: nil}
      assert filter.invalid == []

      assert Filter.clauses(filter) == [
               {:model, :in, ["a", "b"]},
               {:cost_usd, :gte, Decimal.new("1.5")},
               {:request_class, :neq, "ixway_extraction"}
             ]
    end

    test "a bare scalar is equality and a bare list is any-of" do
      filter =
        Filter.parse(%{"where" => %{"status" => "ok", "backend" => ["x"]}}, entity: :requests)

      assert Enum.sort(Filter.clauses(filter)) == [{:backend, :in, ["x"]}, {:status, :eq, "ok"}]
    end

    test "an unknown field, a disallowed op and an uncastable value each land in invalid" do
      filter =
        Filter.parse(
          %{
            "where" => %{
              "and" => [
                %{"colour" => %{"eq" => "red"}},
                %{"status" => %{"gt" => "ok"}},
                %{"cost_usd" => %{"gte" => "1.5abc"}},
                %{"status" => %{"eq" => "ok"}}
              ]
            }
          },
          entity: :requests
        )

      assert Filter.clauses(filter) == [{:status, :eq, "ok"}]

      assert Enum.map(filter.invalid, & &1.reason) == [
               :unknown_field,
               :op_not_allowed,
               :invalid_value
             ]

      assert Enum.map(filter.invalid, & &1.param) == [
               "where.and[0].colour",
               "where.and[1].status",
               "where.and[2].cost_usd"
             ]
    end

    test "an unknown window is invalid and leaves no range" do
      filter = Filter.parse(%{"time_range" => %{"window" => "fortnight"}}, entity: :requests)

      assert filter.time_range == nil

      assert [%{param: "time_range.window", raw: "fortnight", reason: :unknown_window}] =
               filter.invalid
    end

    test "an absolute range parses ISO-8601 and the picker's zoneless form" do
      filter =
        Filter.parse(
          %{"time_range" => %{"from" => "2026-08-27T00:00:00Z", "to" => "2026-08-27T06:30"}},
          entity: :requests
        )

      assert filter.time_range == %{
               window: nil,
               from: ~U[2026-08-27 00:00:00Z],
               to: ~U[2026-08-27 06:30:00Z]
             }
    end

    test "never raises, whatever the shape" do
      for garbage <- [
            nil,
            "text",
            42,
            %{"where" => "text"},
            %{"where" => %{"and" => "text"}},
            %{"where" => %{"model" => %{"in" => 3}}},
            %{"where" => %{"not" => %{"nope" => 1}}},
            %{"time_range" => "yesterday"},
            %{"time_range" => %{"from" => "not a date"}},
            %{"where" => %{"cost_usd" => %{"between" => "x"}}},
            %{"where" => %{"cost_usd" => %{"between" => %{}}}}
          ] do
        filter = Filter.parse(garbage, entity: :requests)
        assert %Filter{entity: :requests} = filter
        assert Filter.clauses(filter) == []
        assert filter.invalid != [], "#{inspect(garbage)} was dropped silently"
      end
    end

    test "fields: restricts to a page's allowlist, parking the rest as not_allowed" do
      filter =
        Filter.parse(%{"where" => %{"status" => "ok", "dialect" => "anthropic"}},
          entity: :requests,
          fields: [:status]
        )

      assert Filter.clauses(filter) == [{:status, :eq, "ok"}]
      assert [%{param: "dialect", reason: :not_allowed}] = filter.invalid
    end
  end

  describe "to_map/1" do
    test "round-trips through parse/2, including between and negation" do
      original =
        Filter.new(:requests)
        |> Filter.put({:model, :in, ["a", "b"]})
        |> Filter.put({:cost_usd, :between, {Decimal.new("1"), nil}})
        |> Filter.put({:request_class, :nin, ["ixway_extraction"]})
        |> Filter.put({:status, :exists, true})
        |> Map.put(:time_range, %{window: :day, from: nil, to: nil})

      reparsed = original |> Filter.to_map() |> Filter.parse(entity: :requests)

      assert reparsed.time_range == original.time_range
      assert Filter.clauses(reparsed) == Filter.clauses(original)
      assert reparsed.invalid == []
    end
  end

  describe "composition" do
    test "put/2 keeps the conjunctive subset flat" do
      filter =
        Filter.new(:requests)
        |> Filter.put({:status, :eq, "ok"})
        |> Filter.put({:backend, :in, ["a"]})

      assert filter.where == {:and, [{:status, :eq, "ok"}, {:backend, :in, ["a"]}]}
    end

    test "merge/2 conjoins clauses and the right-hand range wins" do
      left = Filter.new(:requests) |> Filter.put({:status, :eq, "ok"})
      left = %{left | time_range: %{window: :day, from: nil, to: nil}}

      right = Filter.new(:requests) |> Filter.put({:backend, :eq, "b"})
      right = %{right | time_range: %{window: :week, from: nil, to: nil}}

      merged = Filter.merge(left, right)

      assert Filter.clauses(merged) == [{:status, :eq, "ok"}, {:backend, :eq, "b"}]
      assert merged.time_range.window == :week
      assert Filter.merge(left, Filter.new(:requests)).time_range.window == :day
    end

    test "drop/2 removes every clause on a field and collapses what is left" do
      filter =
        Filter.new(:requests)
        |> Filter.put({:status, :eq, "ok"})
        |> Filter.put({:cost_usd, :gte, Decimal.new(1)})
        |> Filter.put({:cost_usd, :lte, Decimal.new(2)})

      dropped = Filter.drop(filter, :cost_usd)

      assert dropped.where == {:status, :eq, "ok"}
      assert Filter.drop(dropped, :status).where == nil
    end

    test "drop/2 with a leaf removes only that leaf" do
      filter =
        Filter.new(:requests)
        |> Filter.put({:cost_usd, :gte, Decimal.new(1)})
        |> Filter.put({:cost_usd, :lte, Decimal.new(2)})

      assert Filter.drop(filter, {:cost_usd, :lte, Decimal.new(2)}).where ==
               {:cost_usd, :gte, Decimal.new(1)}
    end

    test "without_value/3 shrinks an any-of and removes it when empty" do
      filter = Filter.new(:requests) |> Filter.put({:backend, :in, ["a", "b"]})

      assert Filter.without_value(filter, :backend, "a").where == {:backend, :in, ["b"]}

      assert filter
             |> Filter.without_value(:backend, "a")
             |> Filter.without_value(:backend, "b")
             |> Map.fetch!(:where) == nil
    end

    test "validate/2 prunes disallowed leaves inside nested nodes too" do
      filter = %{
        Filter.new(:requests)
        | where: {:or, [{:status, :eq, "ok"}, {:not, {:dialect, :eq, "anthropic"}}]}
      }

      validated = Filter.validate(filter, [:status])

      assert validated.where == {:status, :eq, "ok"}
      assert [%{param: "dialect", reason: :not_allowed}] = validated.invalid
    end

    test "negate/1 folds into the opposite operator where one exists" do
      assert Filter.negate({:status, :eq, "ok"}) == {:status, :neq, "ok"}
      assert Filter.negate({:backend, :nin, ["a"]}) == {:backend, :in, ["a"]}
      assert Filter.negate({:cost_usd, :exists, true}) == {:cost_usd, :exists, false}
      assert Filter.negate({:cost_usd, :gte, 1}) == {:not, {:cost_usd, :gte, 1}}
      assert Filter.negate({:not, {:cost_usd, :gte, 1}}) == {:cost_usd, :gte, 1}
    end
  end

  describe "time_bounds/2" do
    test "resolves a preset against now and passes an absolute range through" do
      now = ~U[2026-08-28 12:00:00Z]

      week = %{Filter.new(:requests) | time_range: %{window: :week, from: nil, to: nil}}
      assert Filter.time_bounds(week, now) == {~U[2026-08-21 12:00:00Z], nil}

      all = %{Filter.new(:requests) | time_range: %{window: :all, from: nil, to: nil}}
      assert Filter.time_bounds(all, now) == {nil, nil}

      absolute = %{
        Filter.new(:requests)
        | time_range: %{window: nil, from: ~U[2026-08-01 00:00:00Z], to: nil}
      }

      assert Filter.time_bounds(absolute, now) == {~U[2026-08-01 00:00:00Z], nil}
      assert Filter.time_bounds(Filter.new(:requests), now) == {nil, nil}
    end

    test "a calendar window anchors on a UTC boundary and the closed ones carry a stop" do
      # A Friday, mid-afternoon.
      now = ~U[2026-08-28 15:42:07Z]

      assert bounds(:today, now) == {~U[2026-08-28 00:00:00Z], nil}
      assert bounds(:yesterday, now) == {~U[2026-08-27 00:00:00Z], ~U[2026-08-28 00:00:00Z]}
      assert bounds(:this_week, now) == {~U[2026-08-24 00:00:00Z], nil}
      assert bounds(:last_week, now) == {~U[2026-08-17 00:00:00Z], ~U[2026-08-24 00:00:00Z]}
      assert bounds(:this_month, now) == {~U[2026-08-01 00:00:00Z], nil}
      assert bounds(:last_month, now) == {~U[2026-07-01 00:00:00Z], ~U[2026-08-01 00:00:00Z]}
    end

    test "the week pair is ISO — a Monday opens the week it is in, a Sunday closes one" do
      monday = ~U[2026-08-24 09:00:00Z]
      assert bounds(:this_week, monday) == {~U[2026-08-24 00:00:00Z], nil}
      assert bounds(:last_week, monday) == {~U[2026-08-17 00:00:00Z], ~U[2026-08-24 00:00:00Z]}

      # The Sunday that ends that same week still reads it as "this" week.
      sunday = ~U[2026-08-30 23:59:59Z]
      assert bounds(:this_week, sunday) == {~U[2026-08-24 00:00:00Z], nil}
      assert bounds(:last_week, sunday) == {~U[2026-08-17 00:00:00Z], ~U[2026-08-24 00:00:00Z]}
    end

    test "thirty seconds after midnight, today is thirty seconds long and yesterday is whole" do
      now = ~U[2026-08-28 00:00:30Z]

      assert bounds(:today, now) == {~U[2026-08-28 00:00:00Z], nil}
      assert bounds(:yesterday, now) == {~U[2026-08-27 00:00:00Z], ~U[2026-08-28 00:00:00Z]}

      # The rolling day, at the same instant, reaches back into the day before
      # yesterday: that difference is the whole point of the pair.
      assert bounds(:day, now) == {~U[2026-08-27 00:00:30Z], nil}
    end

    test "a month boundary rolls the year over" do
      now = ~U[2026-01-09 06:00:00Z]

      assert bounds(:this_month, now) == {~U[2026-01-01 00:00:00Z], nil}
      assert bounds(:last_month, now) == {~U[2025-12-01 00:00:00Z], ~U[2026-01-01 00:00:00Z]}
    end

    test "every window is bounded, and only the anchored ones close" do
      now = ~U[2026-08-28 15:42:07Z]
      closed = for w <- Filter.windows(), elem(bounds(w, now), 1), do: w

      assert closed == [:yesterday, :last_week, :last_month]
      assert Filter.calendar_windows() -- Filter.windows() == []
    end

    defp bounds(window, now),
      do: Filter.time_bounds(%{Filter.new(:requests) | time_range: window_range(window)}, now)

    defp window_range(window), do: %{window: window, from: nil, to: nil}
  end

  describe "matches?/2" do
    defp row(overrides) do
      Map.merge(
        %{
          resolved_model: "claude-opus-5",
          backend_id: "anthropic",
          status: "ok",
          request_class: "main",
          cost_usd: "0.5",
          unpriced: false,
          key_name: "claude-code",
          account_uuid: nil,
          requested_at: DateTime.utc_now()
        },
        overrides
      )
    end

    defp with_clause(leaf), do: Filter.put(Filter.new(:requests), leaf)

    test "every operator, in both directions" do
      cases = [
        {{:status, :eq, "ok"}, %{status: "ok"}, %{status: "upstream_error"}},
        {{:status, :neq, "ok"}, %{status: "upstream_error"}, %{status: "ok"}},
        {{:backend, :in, ["a", "b"]}, %{backend_id: "b"}, %{backend_id: "c"}},
        {{:backend, :nin, ["a", "b"]}, %{backend_id: "c"}, %{backend_id: "a"}},
        {{:cost_usd, :gt, Decimal.new("1")}, %{cost_usd: "1.5"}, %{cost_usd: "1"}},
        {{:cost_usd, :gte, Decimal.new("1")}, %{cost_usd: "1"}, %{cost_usd: "0.99"}},
        {{:cost_usd, :lt, Decimal.new("1")}, %{cost_usd: "0.5"}, %{cost_usd: "1"}},
        {{:cost_usd, :lte, Decimal.new("1")}, %{cost_usd: "1"}, %{cost_usd: "1.01"}},
        {{:cost_usd, :between, {Decimal.new("1"), Decimal.new("2")}}, %{cost_usd: "1.5"},
         %{cost_usd: "2.5"}},
        {{:cost_usd, :between, {nil, Decimal.new("2")}}, %{cost_usd: "0.1"}, %{cost_usd: "3"}},
        {{:model, :contains, "OPUS"}, %{resolved_model: "claude-opus-5"},
         %{resolved_model: "qwen"}},
        {{:model, :starts_with, "claude"}, %{resolved_model: "claude-opus-5"},
         %{resolved_model: "qwen-claude"}},
        {{:user, :exists, true}, %{account_uuid: "u1"}, %{account_uuid: nil}},
        {{:user, :exists, false}, %{account_uuid: nil}, %{account_uuid: "u1"}},
        {{:unpriced, :eq, true}, %{unpriced: true}, %{unpriced: false}}
      ]

      for {leaf, yes, no} <- cases do
        filter = with_clause(leaf)
        assert Filter.matches?(filter, row(yes)), "#{inspect(leaf)} rejected #{inspect(yes)}"
        refute Filter.matches?(filter, row(no)), "#{inspect(leaf)} accepted #{inspect(no)}"
      end
    end

    test "a nil value satisfies nothing but `exists false`, as in SQL" do
      nil_row = row(%{cost_usd: nil, request_class: nil})

      refute Filter.matches?(with_clause({:cost_usd, :gte, Decimal.new(0)}), nil_row)
      refute Filter.matches?(with_clause({:request_class, :neq, "main"}), nil_row)
      refute Filter.matches?(with_clause({:request_class, :nin, ["main"]}), nil_row)
      assert Filter.matches?(with_clause({:cost_usd, :exists, false}), nil_row)
    end

    test "a missing key cannot match a positive clause and cannot fail a negative one" do
      bare = row(%{}) |> Map.delete(:request_class)

      refute Filter.matches?(with_clause({:request_class, :eq, "main"}), bare)
      refute Filter.matches?(with_clause({:request_class, :in, ["main"]}), bare)
      assert Filter.matches?(with_clause({:request_class, :nin, ["ixway_extraction"]}), bare)
      assert Filter.matches?(with_clause({:request_class, :neq, "ixway_extraction"}), bare)
    end

    test "or and not nodes evaluate as trees" do
      filter = %{
        Filter.new(:requests)
        | where: {:or, [{:status, :eq, "ok"}, {:not, {:backend, :in, ["anthropic"]}}]}
      }

      assert Filter.matches?(filter, row(%{status: "ok"}))
      assert Filter.matches?(filter, row(%{status: "upstream_error", backend_id: "local"}))
      refute Filter.matches?(filter, row(%{status: "upstream_error", backend_id: "anthropic"}))
    end

    test "not over a nil value stays unknown, as NOT (NULL >= 1) does in SQL" do
      filter = %{Filter.new(:requests) | where: {:not, {:cost_usd, :gte, Decimal.new(1)}}}

      refute Filter.matches?(filter, row(%{cost_usd: nil}))
      assert Filter.matches?(filter, row(%{cost_usd: "0.5"}))

      either = %{
        Filter.new(:requests)
        | where: {:or, [{:cost_usd, :gte, Decimal.new(1)}, {:status, :eq, "ok"}]}
      }

      assert Filter.matches?(either, row(%{cost_usd: nil, status: "ok"}))
      refute Filter.matches?(either, row(%{cost_usd: nil, status: "upstream_error"}))
    end

    test "the time range is checked against the row's time field" do
      week = %{Filter.new(:requests) | time_range: %{window: :week, from: nil, to: nil}}

      assert Filter.matches?(week, row(%{}))

      refute Filter.matches?(
               week,
               row(%{requested_at: DateTime.add(DateTime.utc_now(), -8, :day)})
             )

      refute Filter.matches?(week, Map.delete(row(%{}), :requested_at))

      all = %{week | time_range: %{window: :all, from: nil, to: nil}}
      assert Filter.matches?(all, Map.delete(row(%{}), :requested_at))
    end

    test "a closed window excludes a row past its stop, as the SQL does" do
      yesterday = %{Filter.new(:requests) | time_range: window_range(:yesterday)}
      {from, to} = Filter.time_bounds(yesterday, DateTime.utc_now())

      assert Filter.matches?(yesterday, row(%{requested_at: DateTime.add(from, 1, :hour)}))
      refute Filter.matches?(yesterday, row(%{requested_at: to}))
      refute Filter.matches?(yesterday, row(%{requested_at: DateTime.add(from, -1, :second)}))
    end

    test "an empty filter matches everything" do
      assert Filter.matches?(Filter.new(:requests), %{})
      assert Filter.empty?(Filter.new(:requests))
      refute Filter.empty?(with_clause({:status, :eq, "ok"}))
    end
  end

  describe "compound/1, carry/2 and drop_conjunct/2" do
    @or_node {:or, [{:model, :eq, "a"}, {:model, :eq, "b"}]}
    @not_node {:not, {:and, [{:model, :eq, "a"}, {:stream, :eq, true}]}}

    test "compound/1 is what clauses/1 leaves out, at the top level only" do
      filter = %Filter{
        entity: :requests,
        where: {:and, [{:status, :eq, "ok"}, @or_node, @not_node]}
      }

      assert Filter.clauses(filter) == [{:status, :eq, "ok"}]
      assert Filter.compound(filter) == [@or_node, @not_node]
      assert Filter.compound(%{filter | where: @or_node}) == [@or_node]
      assert Filter.compound(%{filter | where: {:status, :eq, "ok"}}) == []
      assert Filter.compound(%{filter | where: nil}) == []
    end

    test "carry/2 conjoins whole nodes and keeps the conjunction flat" do
      bar = %Filter{entity: :requests, where: {:status, :eq, "ok"}}

      assert Filter.carry(bar, [@or_node]).where == {:and, [{:status, :eq, "ok"}, @or_node]}
      assert Filter.carry(%{bar | where: nil}, [@or_node]).where == @or_node
      assert Filter.carry(bar, []).where == {:status, :eq, "ok"}
    end

    test "drop_conjunct/2 removes one top-level node and nothing beneath another" do
      filter = %Filter{entity: :requests, where: {:and, [{:model, :eq, "a"}, @not_node]}}

      assert Filter.drop_conjunct(filter, {:model, :eq, "a"}).where == @not_node
      assert Filter.drop_conjunct(filter, @not_node).where == {:model, :eq, "a"}
      assert Filter.drop_conjunct(%{filter | where: @or_node}, @or_node).where == nil
      assert Filter.drop_conjunct(filter, @or_node) == filter

      # `drop/2` walks the tree, which is why a page carrying compound
      # nodes drops a chip's leaf from its own leaves only.
      assert Filter.drop(filter, {:model, :eq, "a"}).where == {:not, {:stream, :eq, true}}
    end
  end
end
