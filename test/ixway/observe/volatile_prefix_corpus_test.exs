defmodule Ixway.Observe.VolatilePrefixCorpusTest do
  @moduledoc """
  On the redacted session corpus, the volatile-prefix detectors raise nothing
  on the system prompts or the tool definitions of the recorded sessions.

  The 2.1.332 recordings redact tool prose to filler, so the ISO-8601 example
  dates that 2.1.220's tool descriptions carried (stable across turns, never a
  volatile prefix) no longer exist in the corpus. That property — an example
  date in a schema is flagged as `:iso8601` and is byte-identical on every
  turn — runs on the recorded tool lists with one synthetic definition added
  to each turn, together with an ablation showing it can fail. A tokenizer
  that over-matched, or a redactor change that started minting volatile
  shapes into prose, turns the corpus tests red.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.VolatilePrefix
  alias Ixway.SessionFixture

  @sessions ~w(cc-2.1.332-content-bridge cc-2.1.332-subagent-compaction)

  for session <- @sessions do
    @session session

    test "#{session}: no system prompt carries a volatile-shaped token" do
      for exchange <- SessionFixture.load(@session), text <- system_texts(exchange.request) do
        assert VolatilePrefix.scan(text) == [],
               "exchange #{exchange.seq} system prompt: #{inspect(VolatilePrefix.scan(text))}"
      end
    end

    test "#{session}: no tool definition carries a volatile-shaped token" do
      # The 2.1.332 recording redacts tool prose to filler, so the ISO-8601
      # example dates 2.1.220's tool descriptions carried are gone and nothing
      # is flagged. That is the ground truth pinned here: a redactor change
      # that started minting date- or UUID-shaped runs into definitions turns
      # this red.
      for exchange <- SessionFixture.load(@session),
          tool <- exchange.request["tools"] || [] do
        assert VolatilePrefix.scan(Jason.encode!(tool)) == [],
               "exchange #{exchange.seq} tool #{tool["name"]}"
      end
    end
  end

  # The corpus no longer holds a flagged definition, so the property the old
  # corpus exercised — a definition with an example date in its schema is
  # flagged as :iso8601 and is byte-identical on every turn — runs on the
  # recorded tool lists with one synthetic definition added to each turn.
  describe "an example date in a tool schema" do
    @example_date "2026-08-20"

    defp dated_tool(date) do
      %{
        "name" => "ScheduleReview",
        "description" => "Schedules a review.",
        "input_schema" => %{
          "type" => "object",
          "properties" => %{
            "due" => %{"type" => "string", "description" => "Due date, e.g. #{date}"}
          },
          "required" => ["due"]
        }
      }
    end

    defp turns_with_tool(tool_for) do
      for exchange <- SessionFixture.load("cc-2.1.332-subagent-compaction"),
          tools = exchange.request["tools"],
          tools not in [nil, []] do
        {exchange.seq, tools ++ [tool_for.(exchange.seq)]}
      end
    end

    defp definitions(turns) do
      turns
      |> Enum.flat_map(fn {seq, tools} -> Enum.map(tools, &{Jason.encode!(&1), seq}) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    end

    test "is flagged as :iso8601 and is identical on every turn it appears" do
      turns = turns_with_tool(fn _seq -> dated_tool(@example_date) end)
      occurrences = definitions(turns)

      flagged = occurrences |> Map.keys() |> Enum.filter(&(VolatilePrefix.scan(&1) != []))

      assert [json] = flagged
      assert [%{kind: :iso8601, value: @example_date}] = VolatilePrefix.scan(json)
      assert length(Map.fetch!(occurrences, json)) == length(turns)
    end

    test "ABLATION: a date that moves every turn does not appear on every turn" do
      turns = turns_with_tool(fn seq -> dated_tool("2026-08-#{10 + seq}") end)
      occurrences = definitions(turns)

      flagged = occurrences |> Map.keys() |> Enum.filter(&(VolatilePrefix.scan(&1) != []))

      # One definition per distinct date, each on a single turn: the stability
      # assertion above would fail on this, so it can fail on real drift.
      assert length(flagged) == length(turns)
      assert Enum.all?(flagged, &(length(Map.fetch!(occurrences, &1)) == 1))
    end
  end

  defp system_texts(%{"system" => system}) when is_binary(system), do: [system]

  defp system_texts(%{"system" => system}) when is_list(system),
    do: Enum.map(system, &(&1["text"] || ""))

  defp system_texts(_request), do: []
end
