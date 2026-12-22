defmodule Ixway.Ask.SingleQuery do
  @moduledoc """
  Rung 3 of ADR-0069's degradation ladder: the model's only
  job is to produce **one** validated query spec, and ixway does the rest.

  A model whose route cannot carry native tool use — `qwen2.5-coder:32b`
  through Ollama's Anthropic-compat passthrough, which
  emulated the calls in prose and invented the rows (`docs/ask.md`,
  Evidence) — settles every question `ungrounded` under the tool loop, no
  matter how many times it is nudged. This rung makes it useful without
  ever trusting a word it wrote: one turn, no `tools` sent, a reply that is
  expected to be a single JSON object, parsed by `Ixway.Query.Spec.parse/1`
  and run by `Ixway.Query.run/3` under the caller's scope. The answer is
  *ixway's* rendering of the result — this module's `answer/2` headline over
  the query's own table — with the spec as the single citation. The model
  writes no prose that reaches the page as an answer.

  The functions here are pure: extraction, validation, and the sentence
  ixway writes. `Ixway.Ask.Loop` drives the turns, holds the budget, and
  keeps `run/2`'s contract.
  """

  alias Ixway.Observe.Extract.Prompt, as: ExtractPrompt
  alias Ixway.Query.Presenter.Result
  alias Ixway.Query.{Problem, Spec}

  @type attempt ::
          {:ok, map(), Spec.t()}
          | {:invalid, [Problem.t()], map() | nil}

  @doc """
  Reads one model reply as a query spec.

  The object is extracted the way the extraction tier reads a label —
  outermost `{` to outermost `}`, so a model that wraps its object in a
  fence or a sentence still parses — then validated by
  `Ixway.Query.Spec.parse/1`, whose problems are what the repair turn
  feeds back. The raw map is returned alongside a failure so the audit row
  can record what was attempted.
  """
  @spec parse_reply(reply :: String.t()) :: attempt()
  def parse_reply(reply) when is_binary(reply) do
    case ExtractPrompt.parse(reply) do
      {:ok, map} ->
        case Spec.parse(map) do
          {:ok, spec} -> {:ok, map, spec}
          {:error, problems} -> {:invalid, problems, map}
        end

      {:error, _unparseable} ->
        {:invalid, [Problem.new("", "the reply contained no JSON object")], nil}
    end
  end

  @doc "The problems as one line, path first — the shape the repair turn reads back."
  @spec problems_text(problems :: [Problem.t()]) :: String.t()
  def problems_text(problems) do
    Enum.map_join(problems, "; ", fn %Problem{path: path, message: message} ->
      "#{if path == "", do: "query", else: path}: #{message}"
    end)
  end

  @doc """
  What ixway says about a result it ran itself.

  One line, written here and not by the model: what the query asked, how
  much came back, and how long it took. The rows are the answer; the page
  draws them from the result the spec is cited beside.
  """
  @spec answer(spec_map :: map(), result :: Result.t()) :: String.t()
  def answer(spec_map, %Result{} = result) do
    clauses =
      [
        "#{count(result.row_count, "row")} from #{spec_map["from"]}",
        group_clause(spec_map["group_by"]),
        measure_clause(spec_map["aggregate"]),
        window_clause(spec_map["time_range"])
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    "Answered by one query: #{clauses}#{elapsed(result.elapsed_ms)}." <>
      truncation(result)
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp group_clause(keys) when is_list(keys) and keys != [] do
    "grouped by " <> Enum.map_join(keys, " and ", &group_name/1)
  end

  defp group_clause(_keys), do: nil

  defp group_name(%{"time" => grain}), do: grain
  defp group_name(name) when is_binary(name), do: name
  defp group_name(other), do: inspect(other)

  defp measure_clause(aggregates) when is_list(aggregates) and aggregates != [] do
    "measuring " <> Enum.map_join(aggregates, " and ", &Map.get(&1, "as", "?"))
  end

  defp measure_clause(_aggregates), do: nil

  defp window_clause(%{"last" => last}), do: "over the last #{last}"
  defp window_clause(%{"from" => from, "to" => to}), do: "from #{from} to #{to}"
  defp window_clause(_range), do: nil

  defp elapsed(nil), do: ""
  defp elapsed(ms), do: " (#{ms} ms)"

  defp truncation(%Result{truncated: true}),
    do: " The result is truncated — it is not the whole answer."

  defp truncation(_result), do: ""
end
