defmodule Ixway.Routing.TariffCalendar do
  @moduledoc """
  Bounded weekly tariff expansion into half-open UTC windows. Weekdays use ISO
  1..7; an end at or before the start means the next local day (equal is a full
  day). DST folds require `earlier`, `later` or `reject`; gaps require `skip` or
  `reject`. Skipping an occurrence never invents a replacement price. The normal
  tariff completeness validator still requires prices at the observation time.

  The timezone database is explicit and release-locked. No global calendar
  configuration, runtime downloads, or request-path calendar work is introduced.
  """

  @doc "Expands local weekly rules into bounded UTC windows using the specified clock-change policy."
  @spec expand(map(), DateTime.t(), DateTime.t()) :: {:ok, [map()]} | {:error, atom()}
  def expand(%{"version" => 1, "rules" => rules}, now, stop)
      when is_list(rules) and length(rules) in 1..256 do
    Enum.reduce_while(rules, {:ok, []}, fn rule, {:ok, acc} ->
      case expand_rule(rule, now, stop) do
        {:ok, rows} when length(rows) + length(acc) <= 2048 -> {:cont, {:ok, rows ++ acc}}
        _ -> {:halt, {:error, :invalid_calendar}}
      end
    end)
  end

  def expand(_, _, _), do: {:error, :invalid_calendar}

  defp expand_rule(rule, now, stop) when is_map(rule) do
    with true <- Map.keys(rule) -- ~w(model zone weekdays start end fold gap input output) == [],
         true <- rule["fold"] in ~w(earlier later reject) and rule["gap"] in ~w(skip reject),
         days when is_list(days) and length(days) in 1..7 <- rule["weekdays"],
         true <- Enum.all?(days, &(is_integer(&1) and &1 in 1..7)),
         {:ok, left} <- time(rule["start"]),
         {:ok, right} <- time(rule["end"]),
         {:ok, local_now} <- DateTime.shift_zone(now, rule["zone"], Tz.TimeZoneDatabase),
         {:ok, local_stop} <- DateTime.shift_zone(stop, rule["zone"], Tz.TimeZoneDatabase) do
      first = Date.add(DateTime.to_date(local_now), -1)
      last = DateTime.to_date(local_stop)

      if Date.diff(last, first) <= 3 do
        occurrences(rule, first, last, left, right)
      else
        {:error, :horizon_too_long}
      end
    else
      _ -> {:error, :invalid_calendar}
    end
  end

  defp expand_rule(_, _, _), do: {:error, :invalid_calendar}

  defp occurrences(rule, first, last, left, right) do
    first
    |> Date.range(last)
    |> Enum.filter(&(Date.day_of_week(&1) in rule["weekdays"]))
    |> Enum.reduce_while({:ok, []}, fn date, {:ok, acc} ->
      case occurrence(rule, date, left, right) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        :skip -> {:cont, {:ok, acc}}
        :error -> {:halt, {:error, :invalid_calendar}}
      end
    end)
  end

  defp time(value) when is_binary(value) do
    case Time.from_iso8601(value) do
      {:ok, %Time{microsecond: {0, _}} = time} -> {:ok, time}
      _ -> :error
    end
  end

  defp time(_), do: :error

  defp occurrence(rule, date, left, right) do
    end_date = if Time.compare(right, left) == :gt, do: date, else: Date.add(date, 1)

    with {:ok, from} <- boundary(date, left, rule),
         {:ok, to} <- boundary(end_date, right, rule),
         true <- DateTime.compare(from, to) == :lt do
      {:ok,
       rule
       |> Map.take(~w(model input output))
       |> Map.put("effective_from", DateTime.to_iso8601(from))
       |> Map.put("effective_to", DateTime.to_iso8601(to))}
    else
      :skip -> :skip
      _ -> :error
    end
  end

  defp boundary(date, time, %{"fold" => fold, "gap" => gap} = rule) do
    case DateTime.new(date, time, rule["zone"], Tz.TimeZoneDatabase) do
      {:ok, dt} -> utc(dt)
      {:ambiguous, first, _} when fold == "earlier" -> utc(first)
      {:ambiguous, _, last} when fold == "later" -> utc(last)
      {:gap, _, _} when gap == "skip" -> :skip
      _ -> :error
    end
  end

  defp utc(dt), do: DateTime.shift_zone(dt, "Etc/UTC", Tz.TimeZoneDatabase)
end
