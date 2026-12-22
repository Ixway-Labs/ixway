defmodule Ixway.Batches.Optimizer do
  @moduledoc """
  Bounded joint placement: evaluate deterministic rotations and deadline order
  for at most eight jobs against fixed external/running reservations. Each order
  uses the same conservative scheduler. Accept only a complete feasible schedule
  with a lower summed objective than baseline; ties retain baseline. All costs
  share USD plus declared USD/second units. No global optimality is claimed.
  """
  alias Ixway.Batches.Scheduler

  @doc "Compares bounded job orderings against existing reservations and returns the selected placements."
  @spec choose([map()], integer(), [map()], map()) :: map()
  def choose(jobs, now, fixed, capacities) when length(jobs) in 1..8 do
    baseline = place(jobs, now, fixed, capacities)

    orders = [
      Enum.sort_by(jobs, &{&1.deadline, &1.id})
      | for(n <- 1..length(jobs), do: Enum.drop(jobs, n) ++ Enum.take(jobs, n))
    ]

    best =
      Enum.reduce(orders, baseline, fn order, best ->
        candidate = place(order, now, fixed, capacities)
        if score(candidate) < score(best), do: candidate, else: best
      end)

    Map.new(best, fn {id, decision} ->
      {id,
       Map.merge(decision, %{
         "method" => "bounded_joint_orders",
         "joint_size" => length(jobs),
         "joint_objective" => finite_score(best),
         "baseline_objective" => finite_score(baseline)
       })}
    end)
  end

  def choose([], _, _, _), do: %{}

  defp place(jobs, now, fixed, capacities) do
    {placements, _} =
      Enum.reduce(jobs, {%{}, fixed}, fn job, {acc, reservations} ->
        decision =
          Scheduler.choose(
            job.plans,
            job.input,
            job.output,
            now,
            job.deadline,
            reservations,
            capacities
          )

        next = if decision["finish"], do: [decision | reservations], else: reservations
        {Map.put(acc, job.id, decision), next}
      end)

    placements
  end

  defp score(placements) do
    if Enum.all?(placements, fn {_, d} -> is_number(d["objective"]) end),
      do: {0, Enum.sum(Enum.map(placements, fn {_, d} -> d["objective"] end))},
      else: {1, 0}
  end

  defp finite_score(placements) do
    case score(placements) do
      {0, value} -> value
      _ -> nil
    end
  end
end
