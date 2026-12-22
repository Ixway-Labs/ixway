defmodule Ixway.Query.TextTest do
  @moduledoc """
  The typed form of a question (ADR-0068): the text examples read as the
  structured specs they restate, every text form lands on the filter leaf it
  names, a problem points at the characters it concerns, and a refusal says
  what to write instead.

  The round trip over every generatable spec is
  `Ixway.Query.PlannerPropertyTest`'s "the text form round-trips".
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ixway.Query.{Filter, Problem, Spec, Text}
  alias IxwayWeb.ExploreStarters

  # Each text example beside the spec map it restates, `since:` standing for the window.
  @examples [
    {"requests since:7d | stats sum(cost_usd) as spend by time(day), model | shape timeseries",
     %{
       "from" => "requests",
       "time_range" => %{"last" => "7d"},
       "group_by" => [%{"time" => "day"}, "model"],
       "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}],
       "shape" => "timeseries"
     }},
    {"attributions bucket:tool_result and direction:input since:24h " <>
       "| stats sum(tokens) as tool_result_tokens by session | sort -tool_result_tokens | limit 10",
     %{
       "from" => "attributions",
       "time_range" => %{"last" => "24h"},
       "where" => %{
         "and" => [%{"bucket" => %{"eq" => "tool_result"}}, %{"direction" => %{"eq" => "input"}}]
       },
       "group_by" => ["session"],
       "aggregate" => [%{"sum" => "tokens", "as" => "tool_result_tokens"}],
       "order_by" => [%{"tool_result_tokens" => "desc"}],
       "limit" => 10
     }},
    {"requests since:1d | stats error_rate(), count() by time(hour), backend",
     %{
       "from" => "requests",
       "time_range" => %{"last" => "1d"},
       "group_by" => [%{"time" => "hour"}, "backend"],
       "aggregate" => [%{"error_rate" => true}, %{"count" => true}]
     }},
    {"requests key:claude-code and stream:true since:7d " <>
       "| stats p50(ttft_ms), p95(ttft_ms), count() by model | sort -p95_ttft_ms | shape bar",
     %{
       "from" => "requests",
       "time_range" => %{"last" => "7d"},
       "where" => %{
         "and" => [%{"key" => %{"eq" => "claude-code"}}, %{"stream" => %{"eq" => true}}]
       },
       "group_by" => ["model"],
       "aggregate" => [%{"p50" => "ttft_ms"}, %{"p95" => "ttft_ms"}, %{"count" => true}],
       "order_by" => [%{"p95_ttft_ms" => "desc"}],
       "shape" => "bar"
     }},
    {"turns session.user:u_123 since:30d | stats sum(attributed_tokens), count() by activity",
     %{
       "from" => "turns",
       "time_range" => %{"last" => "30d"},
       "where" => %{"session.user" => %{"eq" => "u_123"}},
       "group_by" => ["activity"],
       "aggregate" => [%{"sum" => "attributed_tokens"}, %{"count" => true}]
     }}
  ]

  describe "parse/1" do
    test "the text examples read as the specs written for the same questions" do
      for {text, map} <- @examples do
        assert {:ok, expected} = Spec.parse(map)
        assert {:ok, ^expected} = Text.parse(text), text
      end
    end

    test "each text form lands on the filter leaf it names" do
      cases = [
        {"model:claude", {:model, :eq, "claude"}},
        {"model: claude", {:model, :eq, "claude"}},
        {~s(model:"two words"), {:model, :eq, "two words"}},
        {~s(model:"a*b"), {:model, :eq, "a*b"}},
        {"not model:claude", {:model, :neq, "claude"}},
        {"model:(a or b, c)", {:model, :in, ["a", "b", "c"]}},
        {"not model:(a or b)", {:model, :nin, ["a", "b"]}},
        {"model:claude*", {:model, :starts_with, "claude"}},
        {"model:*sonnet*", {:model, :contains, "sonnet"}},
        {~s(model:*"two words"*), {:model, :contains, "two words"}},
        {"model:*", {:model, :exists, true}},
        {"not model:*", {:model, :exists, false}},
        {"stream:true", {:stream, :eq, true}},
        {"http_status >= 500", {:http_status, :gte, 500}},
        {"http_status>=500", {:http_status, :gte, 500}},
        {"http_status:>=500", {:http_status, :gte, 500}},
        {"http_status < 300", {:http_status, :lt, 300}},
        {"http_status:[400 TO 499]", {:http_status, :between, {400, 499}}},
        {"http_status:[500 to *]", {:http_status, :between, {500, nil}}},
        {"session.archetype:*", {:"session.archetype", :exists, true}}
      ]

      for {condition, leaf} <- cases do
        assert {:ok, spec} = Text.parse("requests " <> condition), condition
        assert spec.filter.where == leaf, condition
      end
    end

    test "and binds tighter than or, may be left out, and parentheses group" do
      assert {:ok, spec} = Text.parse("requests model:a stream:true or model:b")

      assert spec.filter.where ==
               {:or, [{:and, [{:model, :eq, "a"}, {:stream, :eq, true}]}, {:model, :eq, "b"}]}

      assert {:ok, spec} = Text.parse("requests model:a and (stream:true or model:b)")

      assert spec.filter.where ==
               {:and, [{:model, :eq, "a"}, {:or, [{:stream, :eq, true}, {:model, :eq, "b"}]}]}

      assert {:ok, spec} = Text.parse("requests NOT (model:a OR model:b)")
      assert spec.filter.where == {:not, {:or, [{:model, :eq, "a"}, {:model, :eq, "b"}]}}
    end

    test "since: is the time range, by preset, window name or absolute bounds" do
      assert {:ok, %{filter: %Filter{time_range: %{window: :week}}}} =
               Text.parse("requests since:7d")

      assert {:ok, %{filter: %Filter{time_range: %{window: :last_month}}}} =
               Text.parse("requests since:last_month")

      assert {:ok, %{filter: %Filter{time_range: range}}} =
               Text.parse("requests since:2026-09-01T00:00:00Z until:2026-09-02T00:00:00Z")

      assert range == %{window: nil, from: ~U[2026-09-01 00:00:00Z], to: ~U[2026-09-02 00:00:00Z]}
    end

    # A time bound is never a condition, so at the top level it is lifted
    # out of the expression wherever it stands, with the one connector that
    # joined it: `and` binding tighter than `or` must not pull it into one.
    test "since: at the top level bounds the query wherever it is written" do
      either = {:or, [{:model, :eq, "a"}, {:model, :eq, "b"}]}

      for text <- [
            "requests model:a or model:b since:7d",
            "requests since:7d model:a or model:b",
            "requests model:a or model:b and since:7d",
            "requests since:7d and model:a or model:b",
            "requests model:a since:7d or model:b",
            "requests model:a or since:7d and model:b",
            "requests model:a or since:7d or model:b",
            "requests (model:a or model:b) since:7d"
          ] do
        assert {:ok, spec} = Text.parse(text), text
        assert spec.filter.where == either, text
        assert spec.filter.time_range == %{window: :week, from: nil, to: nil}, text
      end

      assert {:ok, spec} = Text.parse("requests model:a and since:7d")
      assert spec.filter.where == {:model, :eq, "a"}

      assert {:ok, spec} =
               Text.parse(
                 "requests model:a since:2026-09-01T00:00:00Z or model:b until:2026-09-02T00:00:00Z"
               )

      assert spec.filter.where == either
      assert spec.filter.time_range.from == ~U[2026-09-01 00:00:00Z]
      assert spec.filter.time_range.to == ~U[2026-09-02 00:00:00Z]

      assert {:ok, spec} = Text.parse("requests model:a | where since:24h")
      assert spec.filter.where == {:model, :eq, "a"}
      assert spec.filter.time_range.window == :day
    end

    test "a since: that is a field's value stays a value" do
      assert {:ok, spec} = Text.parse("requests model: since:7d")
      assert spec.filter.where == {:model, :eq, "since:7d"}
      assert spec.filter.time_range == nil
    end

    test "a query without since: has no range, and the planner's own default applies" do
      assert {:ok, spec} = Text.parse("requests | stats count()")
      assert spec.filter.time_range == nil
    end

    test "| where is and-ed with the head's condition" do
      assert {:ok, spec} = Text.parse("requests model:a since:7d | where stream:true")
      assert spec.filter.where == {:and, [{:model, :eq, "a"}, {:stream, :eq, true}]}
    end

    test "the stages spell the rest of the spec" do
      assert {:ok, spec} =
               Text.parse(
                 "requests since:7d | stats count(*) as n, sum(cost_usd) by model " <>
                   "| sort n desc, model | limit 5 | shape histogram | bins 30"
               )

      assert [%{agg: :count, measure: nil, as: "n"}, %{agg: :sum, measure: :cost_usd}] =
               spec.aggregate

      assert spec.group_by == [:model]
      assert spec.order_by == [{"n", :desc}, {"model", :asc}]
      assert {spec.limit, spec.shape, spec.bins} == {5, :histogram, 30}
    end

    test "a hostile value is a value" do
      value = ~s(x'; DROP TABLE gateway_requests; -- "quoted" \\ back)
      text = "requests model:" <> Text.value_text(value)

      assert {:ok, spec} = Text.parse(text)
      assert spec.filter.where == {:model, :eq, value}
    end
  end

  describe "problems" do
    test "a problem the spec finds points at the text it concerns" do
      text = "requests nope:x modl:y | stats count() by nothing | sort bogus"
      assert {:error, problems} = Text.parse(text)

      assert Enum.map(problems, &snippet(text, &1)) == [
               "nope:x",
               "modl:y",
               "nothing",
               "bogus"
             ]

      assert Enum.find(problems, &(&1.path == "where.and[1].modl")).message =~
               "did you mean model"
    end

    test "a measure written as a field is told where it belongs" do
      text = "requests ttft_ms > 500"
      assert {:error, [problem]} = Text.parse(text)
      assert snippet(text, problem) == "ttft_ms > 500"
      assert problem.message =~ "ttft_ms is a measure"
      assert problem.message =~ "| stats"
    end

    test "a form the field cannot take lists the forms it can" do
      assert {:error, [problem]} = Text.parse("turns summary:retry")
      [_refused, accepted] = String.split(problem.message, "it takes ")
      assert accepted == "summary:*text*, summary:*"
    end

    test "syntax the grammar refuses says what to write instead" do
      cases = [
        {"requests model:*sonnet", "model:*sonnet", "ends-with"},
        {"requests model:a*b", "model:a*b", "only lead or trail"},
        {"requests model=x", "model=x", "field:value"},
        {~s(requests model:"open), ~s("open), "never closed"},
        {"requests http_status:{1 TO 2}", "{", "inclusive"},
        {"requests (model:a", "(", "never closed"},
        {"requests model:(a and b)", "and", "use or"},
        {"requests claude", "claude", "no free-text search"},
        {"requests (model:a or model:b since:7d)", "since:7d", "outside the parentheses"},
        {"requests not (since:7d model:a)", "since:7d", "outside the parentheses"},
        {"requests not since:7d", "since:7d", "cannot be negated"},
        {"requests since:7d | stats count() | where model:x", "where", "before | stats"},
        {"requests | limit 1 | limit 2", "limit", "one | limit"},
        {"requests | explain", "explain", "unknown stage"},
        {"requests since:7d until:2026-09-01T00:00:00Z", "until:2026-09-01T00:00:00Z",
         "absolute since"},
        {"requests | stats sum() by model", "sum()", "needs a measure"},
        {"requests | stats count(cost_usd)", "count(cost_usd)", "takes no measure"},
        {"requests | sort -n desc", "-n desc", "already descending"},
        {"", "", "starts with what it asks about"}
      ]

      for {text, at, says} <- cases do
        assert {:error, [problem | _]} = Text.parse(text), text
        assert snippet(text, problem) == at, "#{text}: #{inspect(problem)}"
        assert problem.message =~ says, "#{text}: #{problem.message}"
      end
    end

    test "a later problem, such as the planner's, is located through the positions" do
      assert {:ok, _spec, positions} = Text.parse_with_positions("requests since:7d | limit 5")

      [located] = Text.locate([Problem.new("time_range", "too wide")], positions)
      assert located.span == {9, 17}

      [nested] = Text.locate([Problem.new("aggregate[0].as", "bad")], %{"aggregate[0]" => {3, 9}})
      assert nested.span == {3, 9}
    end

    test "a problem's wire form carries its span only when it has one" do
      assert Problem.to_map(Problem.new("limit", "x")) == %{path: "limit", message: "x"}

      assert Problem.to_map(Problem.new("limit", "x", {2, 4})) ==
               %{path: "limit", message: "x", span: [2, 4]}
    end
  end

  describe "to_text/1" do
    test "writes each worked example back as its canonical text" do
      for {_text, map} <- @examples do
        assert {:ok, spec} = Spec.parse(map)
        assert {:ok, ^spec} = spec |> Text.to_text() |> Text.parse()
      end

      {:ok, spec} = Spec.parse(elem(hd(@examples), 1))

      assert Text.to_text(spec) ==
               "requests since:7d | stats sum(cost_usd) as spend by time(day), model | shape timeseries"
    end

    test "every starter the explorer opens on has a text that reads back to it" do
      for starter <- ExploreStarters.all() do
        assert {:ok, spec} = Spec.parse(starter.spec), starter.id
        assert {:ok, ^spec} = spec |> Text.to_text() |> Text.parse(), starter.id
      end
    end

    test "a top-level or is parenthesised when a range follows it" do
      {:ok, spec} = Text.parse("requests (model:a or model:b) since:7d")
      assert Text.to_text(spec) == "requests (model:a or model:b) since:7d"
    end

    test "a keyword, a wildcard or a separator in a value is quoted" do
      for value <- ["or", "TO", "a*", "two words", ">5", "", ~s(say "hi"), ~s(a"b\\)] do
        text = Text.value_text(value)
        assert String.starts_with?(text, "\""), "#{inspect(value)} → #{text}"

        assert {:ok, %{filter: %{where: {:model, :eq, ^value}}}} =
                 Text.parse("requests model:" <> text)
      end

      # A backslash only escapes inside quotes; in a bare word it is itself.
      assert Text.value_text("claude-sonnet-4-5") == "claude-sonnet-4-5"
      assert Text.value_text("a\\b") == "a\\b"
    end

    property "an arbitrary string survives every value position" do
      check all(value <- string(:printable, max_length: 16), max_runs: 200) do
        for {where, text} <- [
              {{:model, :eq, value}, "model:" <> Text.value_text(value)},
              {{:model, :in, [value, "x"]}, "model:(#{Text.value_text(value)} or x)"},
              {{:model, :contains, value}, "model:*#{Text.value_text(value)}*"},
              {{:model, :starts_with, value}, "model:#{Text.value_text(value)}*"}
            ] do
          assert {:ok, %{filter: %{where: ^where}}} = Text.parse("requests " <> text), text
        end
      end
    end
  end

  describe "complete/3" do
    test "the first word is an entity" do
      assert %{from: 0, to: 3, items: items} = Text.complete("req", 3)
      assert Enum.map(items, & &1.value) == ["requests "]
      assert hd(items).detail != ""
    end

    test "a condition offers the entity's fields, joined ones included, by prefix" do
      %{from: 9, items: items} = Text.complete("requests mod", 12)
      assert Enum.map(items, & &1.value) == ["model:"]

      %{items: items} = Text.complete("requests archety", 16)
      assert "session.archetype:" in Enum.map(items, & &1.value)
    end

    test "after a field's colon, its values — static, supplied, or since:'s windows" do
      %{from: 16, items: items} = Text.complete("requests status:", 16)
      values = Enum.map(items, & &1.value)
      assert "ok" in values and "upstream_error" in values and "*" in values

      %{items: items} =
        Text.complete("requests model:cl", 17, options: %{model: ["claude-x", "gpt"]})

      assert Enum.map(items, & &1.value) == ["claude-x"]

      %{items: items} = Text.complete("requests since:", 15)
      assert "7d" in Enum.map(items, & &1.value)
      assert "today" in Enum.map(items, & &1.value)
    end

    test "a stage name after a pipe, then the stage's own vocabulary" do
      %{items: items} = Text.complete("requests | ", 11)

      assert Enum.map(items, & &1.value) ==
               ~w(where stats sort limit shape bins) |> Enum.map(&(&1 <> " "))

      %{items: items} = Text.complete("requests | stats p9", 19)
      assert Enum.map(items, & &1.value) == ["p95(", "p99("]

      %{items: items} = Text.complete("requests | stats p95(tt", 23)
      assert "ttft_ms)" in Enum.map(items, & &1.value)
      refute "cost_usd)" in Enum.map(items, & &1.value)

      %{items: items} = Text.complete("requests | stats count() by time(", 33)
      assert "day)" in Enum.map(items, & &1.value)

      %{items: items} = Text.complete("requests | stats count() by mo", 30)
      assert "model" in Enum.map(items, & &1.value)
    end

    test "sort offers the result columns the stats stage names" do
      text = "requests | stats count() as n, sum(cost_usd) by model | sort -"
      %{from: from, items: items} = Text.complete(text, String.length(text))
      assert from == String.length(text)
      assert Enum.map(items, & &1.value) == ["model", "n", "sum_cost_usd"]
    end

    test "offsets are codepoints, so a combining mark does not shift them" do
      # "é" as e + U+0301 is one grapheme and two codepoints.
      text = "requests model:e\u0301 mod"
      # 21 codepoints; `mod` is 18..21. Counted in graphemes it would be 17..20.
      %{from: from, to: to, items: items} = Text.complete(text, 21)
      assert {from, to} == {18, 21}
      assert Enum.map(items, & &1.value) == ["model:"]
    end

    test "inside an open quote there is nothing to offer" do
      assert %{items: []} = Text.complete(~s(requests model:"cla), 19)
    end

    property "neither parsing nor completing raises, whatever is typed" do
      check all(
              text <- one_of([string(:printable, max_length: 40), fragments()]),
              cursor <- integer(-2..45),
              max_runs: 300
            ) do
        assert match?({:ok, %Spec{}}, Text.parse(text)) or
                 match?({:error, [_ | _]}, Text.parse(text))

        assert %{from: from, to: to, items: items} = Text.complete(text, cursor)
        assert from <= to and is_list(items)
      end
    end
  end

  # Text built from the grammar's own pieces reaches deeper than printable
  # noise, which mostly fails at the first word.
  defp fragments do
    pieces =
      ["requests", "turns", "model:", "status:ok", "since:7d", "|", "stats", "sum(", "cost_usd"] ++
        [")", "count()", "by", "time(", "day", ",", "sort", "-", "limit", "5", "or", "and"] ++
        ["not", "(", "[", "TO", "]", "*", "\"", ":>", ">=", "model:*", "{"]

    map(list_of(member_of(pieces), max_length: 12), &Enum.join(&1, " "))
  end

  # Spans are codepoint offsets, not graphemes.
  defp snippet(text, %Problem{span: {start, stop}}),
    do: text |> String.to_charlist() |> Enum.slice(start, stop - start) |> List.to_string()
end
