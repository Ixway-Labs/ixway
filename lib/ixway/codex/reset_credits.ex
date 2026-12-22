defmodule Ixway.Codex.ResetCredits do
  @moduledoc """
  Normalizes banked reset observations and evaluates contributor redemption policy. The
  usage endpoint supplies the initial count. A successful detail read can
  report a newer count and may list fewer rows than are available. Persist
  only the count, coverage and expiry for contributor display.
  """

  @fresh_seconds 120
  @max_credits 1_000

  @doc "Extracts a bounded count of available reset credits when the provider supplies one."
  @spec summary(term()) :: map() | nil
  def summary(%{"available_count" => count})
      when is_integer(count) and count in 0..@max_credits,
      do: %{"available_count" => count}

  def summary(_), do: nil

  @doc "Reconciles the credit list with the previous reset summary."
  @spec with_details(map(), term()) :: map()
  def with_details(previous, %{"credits" => rows} = response)
      when is_list(rows) and length(rows) <= @max_credits do
    available = Enum.filter(rows, &match?(%{"status" => "available"}, &1))

    with %{"available_count" => count} = latest <- summary(response),
         true <- length(available) <= count,
         true <- valid_ids?(available),
         details <- Enum.map(available, &detail/1),
         true <- Enum.all?(details, &is_map/1) do
      Map.put(latest, "details", details)
    else
      _ -> previous
    end
  end

  def with_details(summary, _), do: summary

  defp valid_ids?(rows) do
    ids = Enum.map(rows, & &1["id"])

    Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..256)) and
      length(Enum.uniq(ids)) == length(ids)
  end

  defp detail(%{"reset_type" => type} = credit) do
    expiry = expiry(credit["expires_at"])

    unless expiry == :invalid do
      %{"expires_at" => expiry, "windows" => windows(type)}
    end
  end

  defp detail(_), do: nil

  defp expiry(nil), do: nil

  defp expiry(text) when is_binary(text) and byte_size(text) <= 40 do
    case DateTime.from_iso8601(text) do
      {:ok, date, _offset} -> DateTime.to_unix(date)
      _ -> :invalid
    end
  end

  defp expiry(_), do: :invalid

  defp windows("codex_rate_limits"), do: ["five_hour", "weekly"]
  defp windows(_), do: []

  @doc "Validate the contributor's lead time and the count to leave banked."
  @spec policy(map()) :: {:ok, map()} | {:error, :invalid_reset_policy}
  def policy(%{"enabled" => value} = params) when value in [true, "true"] do
    with {hours, ""} when hours in 1..48 <- bounded_integer(params["lead_hours"]),
         {reserve, ""} when reserve in 0..@max_credits <- bounded_integer(params["reserve"]) do
      {:ok, %{"lead_hours" => hours, "reserve" => reserve}}
    else
      _ -> {:error, :invalid_reset_policy}
    end
  end

  def policy(%{"enabled" => value}) when value in [false, "false"], do: {:ok, %{}}
  def policy(_), do: {:error, :invalid_reset_policy}

  defp bounded_integer(value) when is_binary(value) and byte_size(value) <= 4,
    do: Integer.parse(value)

  defp bounded_integer(value) when is_integer(value), do: {value, ""}
  defp bounded_integer(_), do: :error

  @doc "A still-exhausted, main weekly allowance within the contributor's lead time."
  @spec due_at(map(), map(), integer()) :: integer() | nil
  def due_at(
        %{
          "windows" => windows,
          "main_limit_reached" => true,
          "additional_limits_allowed" => true
        },
        %{"lead_hours" => hours},
        now
      ) do
    with %{"used_percent" => used, "reset_at" => reset_at} <- weekly(windows, now),
         true <- used == 100 and reset_at > now + 5 and reset_at <= now + hours * 3600,
         true <- Enum.all?(windows, &covered_or_available?(&1, now)) do
      reset_at
    else
      _ -> nil
    end
  end

  def due_at(_quota, _policy, _now), do: nil

  defp covered_or_available?(%{"reset_at" => reset}, now) when reset <= now, do: false

  defp covered_or_available?(%{"bucket" => "all-models", "limit_window_seconds" => seconds}, _now)
       when seconds in [18_000, 604_800],
       do: true

  defp covered_or_available?(window, _now), do: window["used_percent"] < 100

  @doc "Select the earliest usable full reset, leaving the contributor's reserve."
  @spec select(map(), non_neg_integer(), integer()) :: String.t() | nil
  def select(%{"credits" => rows} = response, reserve, now) when is_list(rows) do
    with %{"details" => details, "available_count" => count} <- with_details(%{}, response),
         true <- count == length(details) and count > reserve,
         true <- Enum.all?(details, &unexpired?(&1["expires_at"], now)),
         {%{"id" => id}, _} <-
           rows
           |> Enum.filter(&match?(%{"status" => "available"}, &1))
           |> Enum.zip(details)
           |> Enum.filter(fn {_, detail} -> "weekly" in detail["windows"] end)
           |> Enum.min_by(fn {_, detail} -> detail["expires_at"] end, fn -> nil end) do
      id
    else
      _ -> nil
    end
  end

  def select(_details, _reserve, _now), do: nil

  defp unexpired?(nil, _now), do: true
  defp unexpired?(expiry, now), do: expiry > now

  @doc "Reports the contributor’s reset allowance using observation freshness and quota windows."
  @spec contribution(map(), integer()) :: map()
  def contribution(%{resets: resets, windows: windows, checked_at: checked} = row, now) do
    fresh? = is_integer(checked) and checked + @fresh_seconds > now

    row
    |> Map.drop([:resets, :windows, :checked_at])
    |> Map.put(:reset_allowance, %{
      banked: banked(resets, fresh?, now),
      weekly: if(fresh?, do: weekly(windows, now))
    })
  end

  defp banked(%{"available_count" => count} = resets, true, now) do
    details = Map.get(resets, "details", [])

    if Enum.any?(details, fn %{"expires_at" => expiry} -> is_integer(expiry) and expiry <= now end) do
      :stale
    else
      %{count: count, details: details}
    end
  end

  defp banked(%{"available_count" => _count}, false, _now), do: :stale
  defp banked(_, _, _), do: :unknown

  defp weekly(windows, now) when is_list(windows) do
    Enum.find(windows, fn
      %{"bucket" => "all-models", "limit_window_seconds" => 604_800, "reset_at" => reset_at} ->
        is_integer(reset_at) and reset_at > now

      _ ->
        false
    end)
  end

  defp weekly(_, _), do: nil
end
