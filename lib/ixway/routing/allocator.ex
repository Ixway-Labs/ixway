defmodule Ixway.Routing.Allocator do
  @moduledoc """
  Pure drain-and-ack allocator. `held` is charged capacity; `limit` is the next
  admission fence. Reducing the fence does not free capacity until its exact
  revision is acknowledged with active <= limit. Stale owners retain held
  capacity indefinitely. A timeout is NOT proof that an upstream stopped.
  Live demand receives deterministic proportional shares; ties use owner id.
  """

  @doc "Computes the next grants, keeping drained capacity charged until the owner acknowledges the fence."
  @spec step(map(), String.t(), map(), non_neg_integer(), integer()) :: map()
  def step(owners, owner, report, budget, now) do
    row = Map.get(owners, owner, %{"held" => 0, "limit" => 0, "revision" => 0})

    held =
      if report["revision"] == row["revision"] and report["active"] <= row["limit"],
        do: row["limit"],
        else: row["held"]

    row =
      Map.merge(row, %{
        "held" => held,
        "seen" => now,
        "demand" =>
          min(report["active"] + report["queued"] + Map.get(report, "demand", 0) + 1, 100_000)
      })

    owners = Map.put(owners, owner, row)
    desired = shares(owners, budget, now)

    # Publish reductions before assigning free slots. held remains unchanged.
    owners =
      Map.new(owners, fn {id, row} ->
        target = Map.get(desired, id, 0)
        {id, if(target < row["limit"], do: fence(row, target), else: row)}
      end)

    free = max(budget - Enum.sum(Enum.map(owners, fn {_, row} -> row["held"] end)), 0)

    {owners, _} =
      Enum.reduce(Enum.sort(owners), {owners, free}, fn {id, row}, {acc, left} ->
        # No increase while a reduction is unacknowledged: old acknowledgements
        # cannot be mistaken for proof that the newly increased fence drained.
        extra =
          if row["held"] == row["limit"],
            do: min(left, max(Map.get(desired, id, 0) - row["held"], 0)),
            else: 0

        updated =
          if extra > 0,
            do: row |> fence(row["limit"] + extra) |> Map.put("held", row["held"] + extra),
            else: row

        {Map.put(acc, id, updated), left - extra}
      end)

    owners
  end

  defp shares(owners, budget, now) do
    live =
      Enum.filter(owners, fn {_, row} -> row["fenced"] != true and now - row["seen"] < 10_000 end)

    total = Enum.sum(Enum.map(live, fn {_, row} -> row["demand"] end))

    if total == 0 do
      %{}
    else
      base = Map.new(live, fn {id, row} -> {id, div(budget * row["demand"], total)} end)
      remaining = budget - Enum.sum(Map.values(base))

      live
      |> Enum.sort_by(fn {id, row} -> {-rem(budget * row["demand"], total), id} end)
      |> Enum.take(remaining)
      |> Enum.reduce(base, fn {id, _}, acc -> Map.update!(acc, id, &(&1 + 1)) end)
    end
  end

  defp fence(row, limit),
    do: Map.merge(row, %{"limit" => limit, "revision" => row["revision"] + 1})
end
