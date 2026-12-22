defmodule Ixway.Routing.Intelligence.Policy do
  @moduledoc "Pure composition and replay of typed evidence. Eligibility always belongs to the router."
  alias Ixway.Routing.Intelligence.Config

  @doc "Applies the adequacy threshold and withholds judgment on likely environmental failures."
  @spec answer(response :: map(), threshold :: number()) :: {String.t(), String.t() | nil}
  def answer(%{"answers" => answers}, threshold) do
    probabilities = get_in(answers, ["adequacy", "probabilities"]) || %{}
    environment = get_in(answers, ["environmental_failure", "noul"])

    cond do
      is_number(environment) and environment >= threshold -> {"unknown", "environmental_failure"}
      Map.get(probabilities, "escalate", 0) >= threshold -> {"escalate", nil}
      Map.get(probabilities, "adequate", 0) >= threshold -> {"adequate", nil}
      true -> {"unknown", "uncertain_answer"}
    end
  end

  @doc """
  Reads a `kind` judgment (ADR-0287) against a Task intent threshold.

    * `{:label, task, p}` — one of `tasks` is the most probable answer, at
      or above `threshold`.
    * `{:other, p}` — the judge is confident the request is none of them.
    * `{:uncertain, reason, p}` — `"unknown_task"` when the most probable
      answer is `unknown` (or a value outside `tasks`), `"low_confidence"`
      when the most probable answer is below the threshold or tied.

  The most probable answer is read from the probabilities, never from a
  bare `choice` field, so a tie is never resolved by wire order.
  """
  @spec kind(answers :: map() | nil, tasks :: [String.t()], threshold :: number()) ::
          {:label, String.t(), float()} | {:other, float()} | {:uncertain, String.t(), float()}
  def kind(answers, tasks, threshold) do
    answers
    |> kind_probabilities()
    |> Enum.sort_by(fn {_label, p} -> -p end)
    |> kind_outcome(tasks, threshold)
  end

  defp kind_probabilities(answers) do
    for {label, p} <- get_in(answers || %{}, ["kind", "probabilities"]) || %{},
        is_binary(label) and is_number(p),
        do: {label, p * 1.0}
  end

  defp kind_outcome([], _tasks, _threshold), do: {:uncertain, "unknown_task", 0.0}

  defp kind_outcome([{_top, p}, {_next, p} | _rest], _tasks, _threshold),
    do: {:uncertain, "low_confidence", p}

  defp kind_outcome([{"unknown", p} | _rest], _tasks, _threshold),
    do: {:uncertain, "unknown_task", p}

  defp kind_outcome([{_top, p} | _rest], _tasks, threshold) when p < threshold,
    do: {:uncertain, "low_confidence", p}

  defp kind_outcome([{"other", p} | _rest], _tasks, _threshold), do: {:other, p}

  defp kind_outcome([{top, p} | _rest], tasks, _threshold) do
    if top in tasks, do: {:label, top, p}, else: {:uncertain, "unknown_task", p}
  end

  @doc "The most probable answer of a `kind` judgment and its probability, or nil."
  @spec kind_top(answers :: map() | nil) :: {String.t(), float()} | nil
  def kind_top(answers) do
    probabilities = get_in(answers || %{}, ["kind", "probabilities"]) || %{}

    probabilities
    |> Enum.filter(fn {label, p} -> is_binary(label) and is_number(p) end)
    |> Enum.max_by(fn {_label, p} -> p end, fn -> nil end)
    |> case do
      nil -> nil
      {label, p} -> {label, p * 1.0}
    end
  end

  @doc "Uses the permitted evidence to rank candidates or abstains when it cannot support a choice."
  @spec rank(evidence :: map(), candidates :: [map()], states :: [map()], policy :: map()) ::
          {:ok, [map()], String.t()} | {:abstain, String.t()}
  def rank(evidence, candidates, states, policy) do
    cond do
      policy["purpose"] != "task" and is_map(evidence["answer"]) ->
        escalate(candidates, states, policy["capable"])

      policy["purpose"] != "answer" and is_map(evidence["task"]) ->
        task(evidence["task"], candidates, policy)

      true ->
        {:abstain, "no_evidence"}
    end
  end

  defp escalate(candidates, states, capable) do
    classes = Map.new(states, &{Config.target_id(&1), &1["capability_class"]})
    {preferred, rest} = Enum.split_with(candidates, &(classes[Config.target_id(&1)] == capable))

    if preferred == [],
      do: {:abstain, "capable_tier_unavailable"},
      else: {:ok, preferred ++ rest, "answer_escalation"}
  end

  defp task(task, candidates, policy) do
    answers = task["answers"] || %{}

    scores =
      Map.new(
        candidates,
        &{Config.target_id(&1), get_in(answers, [Config.target_id(&1), "noul"])}
      )

    cond do
      Enum.any?(scores, fn {_id, value} -> not is_number(value) end) ->
        {:abstain, "incomplete_candidate_evidence"}

      get_in(answers, ["work_kind", "choice"]) == "unknown" ->
        {:abstain, "unknown_task"}

      true ->
        {qualified, rest} =
          Enum.split_with(candidates, &(scores[Config.target_id(&1)] >= policy["threshold"]))

        if qualified == [] do
          {:abstain, "no_qualified_candidate"}
        else
          {:ok, by_cost(qualified, policy["costs"] || %{}) ++ rest, "candidate_adequacy"}
        end
    end
  end

  # An unknown price cannot silently become the cheapest candidate. When any
  # qualified target is unpriced, retain declared order for the whole set.
  defp by_cost(candidates, costs) do
    if Enum.all?(candidates, &is_number(costs[Config.target_id(&1)])),
      do: Enum.sort_by(candidates, &costs[Config.target_id(&1)]),
      else: candidates
  end
end
