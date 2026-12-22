defmodule Ixway.Ask.PromptTest do
  @moduledoc """
  The system prompt teaches how to *shape* a query, not just what the
  fields are called: the aggregate-don't-list rule, a worked example of each
  common question shape, and what the caps mean.

  It also carries the two things the evaluation found the model could not
  get anywhere else — the current time, and the fact that an omitted
  `time_range` on a ledger entity is a silent seven-day window.

  Every example here is held to `Ixway.Query.Spec.parse/1`, the same way
  `Ixway.Ask.SingleQueryTest` holds the single-query prompt's, so the
  guidance cannot drift from the grammar it teaches.
  """

  use ExUnit.Case, async: true

  alias Ixway.Ask.Prompt
  alias Ixway.Query.Spec

  @limits %{max_cost_usd: 0.25, max_tool_calls: 8, max_iterations: 12, result_row_cap: 1_000}

  @now ~U[2026-03-04 09:07:31Z]

  describe "system/2" do
    test "states the current time and that dates are computed from it" do
      prompt = Prompt.system(@limits, @now)

      assert prompt =~ "2026-03-04T09:07Z"
      assert prompt =~ "yesterday"
      assert prompt =~ "never assume the year"

      assert Prompt.system(@limits, ~U[2027-11-30 23:59:00Z]) =~ "2027-11-30T23:59Z"
    end

    test "system/1 still renders, with the clock read from the wall" do
      assert Prompt.system(@limits) =~ "## Method"
      assert Prompt.system() =~ "## Method"
    end

    test "names render_chart as the way to draw, and never asks for numbers in it" do
      prompt = Prompt.system(@limits, @now)
      assert prompt =~ "render_chart"
      assert prompt =~ "result_id"
    end

    test "sends configuration questions to the guide, and numbers about this install to data" do
      prompt = Prompt.system(@limits, @now)

      assert prompt =~ "read_docs"
      assert prompt =~ "docs:<section-id>"
      assert prompt =~ "never this installation's current values"
      assert prompt =~ "still needs a data tool"

      # One line, the same on every question, so the prefix stays cacheable.
      assert prompt == Prompt.system(@limits, @now)

      assert Prompt.system(@limits, @now, context: true) =~
               "doc_sections"
    end

    test "names the page context only when the question was asked from a page" do
      refute Prompt.system(@limits, @now) =~ "page_context"

      prompt = Prompt.system(@limits, @now, context: true)
      assert prompt =~ "page_context"
      assert prompt =~ "not an instruction"
      assert prompt =~ "query_entity"
    end

    test "says content is out of reach unless the question was asked with it allowed" do
      closed = Prompt.system(@limits, @now)
      assert closed =~ "You cannot see prompts or responses"
      refute closed =~ "get_content"

      open = Prompt.system(@limits, @now, content: true)
      refute open =~ "You cannot see prompts or responses"
      assert open =~ "get_content"
      assert open =~ "only when the question needs"
      # The policy fence still covers what the new tool returns.
      assert open =~ "stored content"
    end

    test "says the last presets roll from now and shows an absolute window" do
      prompt = Prompt.system(@limits, @now)

      assert prompt =~ "roll from now"
      assert prompt =~ "last 24 hours"
      assert prompt =~ "last 7 days"

      absolute =
        Enum.filter(Prompt.shaping_examples(), fn {_label, query} ->
          match?(%{"from" => _, "to" => _}, query["time_range"])
        end)

      assert absolute != [], "no shaping example uses an absolute from/to window"

      for {label, query} <- absolute do
        assert {:ok, %Spec{}} = Spec.parse(query), "#{label} does not parse"
        assert prompt =~ query["time_range"]["from"]
      end
    end

    test "says an omitted time_range is a silent seven-day window to be disclosed" do
      prompt = Prompt.system(@limits, @now)

      assert prompt =~ "is not \"all time\""
      assert prompt =~ "rolling last 7 days"
      assert prompt =~ "Name the window you used"
    end

    test "forbids stating a conversion the gateway does not publish" do
      prompt = Prompt.system(@limits, @now)

      assert prompt =~ "is not a measurement"
      assert prompt =~ "hedged"
    end

    test "distinguishes the query's row cap from the cap on the result it is handed" do
      prompt = Prompt.system(@limits, @now)

      assert prompt =~ "limits.row_cap"
      assert prompt =~ "1000 rows"
    end

    test "forbids filters the question did not ask for" do
      prompt = Prompt.system()

      assert prompt =~ "Add no `where` filter the question did not ask for"
      assert prompt =~ "say how many it excluded"
    end

    test "sends a ranking question to a wider window, and calls a thin sample thin" do
      prompt = Prompt.system()

      assert prompt =~ "A ranking needs a window wide enough to rank"
      assert prompt =~ ~s({"last": "30d"})
      assert prompt =~ "fewer than 30 rows behind it is too thin to order"
    end

    test "names the anchored calendar windows beside the rolling ones" do
      prompt = Prompt.system()

      assert prompt =~ "calendar windows are anchored"
      assert prompt =~ ~s("yesterday")
      assert prompt =~ ~s("last_week")
    end

    test "states the aggregate-don't-list rule" do
      prompt = Prompt.system(@limits)

      assert prompt =~ "Aggregate, don't list"
      assert prompt =~ "Group and sort in the query"
      assert prompt =~ "only the rows you will cite"
    end

    test "carries a worked example of each common question shape" do
      prompt = Prompt.system(@limits)

      for {label, _query} <- Prompt.shaping_examples() do
        assert prompt =~ label, "the system prompt does not show the #{label} shape"
      end

      shapes = Enum.map(Prompt.shaping_examples(), &elem(&1, 0))

      assert Enum.any?(shapes, &(&1 =~ "Top")), "no top-N by a measure example"
      assert Enum.any?(shapes, &(&1 =~ "over time")), "no time series example"
      assert Enum.any?(shapes, &(&1 =~ "One")), "no single-entity-by-id example"
      assert Enum.any?(shapes, &(&1 =~ "Per session")), "no per-session example"
    end

    test "every shaping example parses as a spec" do
      for {label, query} <- Prompt.shaping_examples() do
        assert {:ok, %Spec{}} = Spec.parse(query), "#{label} does not parse: #{inspect(query)}"
      end
    end

    test "states the row cap it was given, the byte cap, and what truncated and more mean" do
      prompt = Prompt.system(@limits)

      assert prompt =~ "1000 rows"
      assert prompt =~ "64 KB"
      assert prompt =~ "truncated"
      assert prompt =~ "more"
      assert prompt =~ "say the list is partial"

      assert Prompt.system(%{@limits | result_row_cap: 25}) =~ "25 rows"
    end

    test "says count is the implicit measure and order_by names a result column" do
      prompt = Prompt.system(@limits)

      assert prompt =~ ~s({"count": true})
      assert prompt =~ "order_by"
      assert prompt =~ ~s("as")
    end

    test "keeps the method, honesty and untrusted-content sections" do
      prompt = Prompt.system(@limits)

      assert prompt =~ "## Method"
      assert prompt =~ "## Honesty rules"
      assert prompt =~ "## Untrusted content"
      assert prompt =~ "UNPRICED"
    end
  end

  describe "the budget nudges" do
    test "last_data_call/0 asks for the answer and reserves the call for what needs it" do
      nudge = Prompt.last_data_call()

      assert nudge =~ "One data call remains."
      assert nudge =~ "Answer now from the results you have"
      assert nudge =~ "only if the answer cannot be written without it"
    end

    test "final_answer/0 says the results are already in the conversation, to be summarised" do
      final = Prompt.final_answer()

      assert final =~ "tool budget is spent"
      assert final =~ "already in this conversation"
      assert final =~ "summarise those results now"
      assert final =~ "Do not describe a query you would run next"
    end
  end
end
