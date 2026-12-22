defmodule Ixway.Subscriptions.Quota do
  @moduledoc "Bounded subscription observations. Percentages are comparable fractions, never token balances."
  alias Ixway.Gateway.Subscription

  @doc "Validates observation age and converts quota windows to comparable usage fractions."
  @spec normalize(term(), integer()) :: {:ok, map()} | {:error, atom()}
  def normalize(body, now) when is_map(body) do
    with observed when is_integer(observed) and observed <= now and observed > now - 120 <-
           body["observed_at"],
         source when is_binary(source) and byte_size(source) in 1..128 <- body["source"],
         windows when is_list(windows) and length(windows) in 1..32 <- body["windows"],
         true <- Enum.all?(windows, &valid_window?(&1, observed)),
         true <- length(Enum.uniq_by(windows, & &1["name"])) == length(windows),
         allowed when is_boolean(allowed) <- Map.get(body, "allowed", true) do
      {:ok,
       %{
         "observed_at" => observed,
         "source" => source,
         "allowed" => allowed,
         "windows" =>
           Enum.map(
             windows,
             &Map.take(
               &1,
               ~w(name used_percent reset_at duration_seconds bucket models refill_on_reset)
             )
           )
       }}
    else
      _ -> {:error, :invalid_quota_observation}
    end
  end

  def normalize(_, _), do: {:error, :invalid_quota_observation}

  defp valid_window?(w, observed) when is_map(w) do
    Subscription.text?(w["name"], 128) and
      optional_duration?(w["duration_seconds"]) and optional_bucket?(w["bucket"]) and
      optional_models?(w["models"]) and valid_refill?(w) and
      valid_percent?(w["used_percent"]) and valid_reset?(w["reset_at"], observed)
  end

  defp valid_window?(_, _), do: false

  defp valid_refill?(%{"refill_on_reset" => true, "reset_at" => reset}), do: is_integer(reset)
  defp valid_refill?(window), do: Map.get(window, "refill_on_reset", false) == false

  defp valid_percent?(value), do: is_number(value) and value >= 0 and value <= 100
  defp valid_reset?(nil, _), do: true

  defp valid_reset?(value, observed),
    do: is_integer(value) and value > observed and value <= observed + 366 * 86_400

  defp optional_duration?(nil), do: true
  defp optional_duration?(value), do: is_integer(value) and value in 1..31_622_400
  defp optional_bucket?(nil), do: true
  defp optional_bucket?(value), do: Subscription.text?(value, 128)
  defp optional_models?(nil), do: true

  defp optional_models?(value),
    do:
      is_list(value) and length(value) in 1..64 and
        Enum.all?(value, &Subscription.text?(&1, 128))

  @doc "ZAI's published quota query separates token allowance from unrelated MCP-call limits."
  @spec zai(term(), integer()) :: {:ok, map()} | {:error, atom()}
  def zai(%{"data" => %{"limits" => limits}} = body, now)
      when is_list(limits) and length(limits) <= 32 do
    if body["success"] == false or not Enum.all?(limits, &is_map/1) do
      {:error, :invalid_quota_observation}
    else
      windows =
        limits
        |> Enum.filter(&(&1["type"] == "TOKENS_LIMIT"))
        |> Enum.with_index()
        |> Enum.map(fn {w, index} ->
          %{
            "name" => "tokens_#{index}",
            "used_percent" => w["percentage"],
            "reset_at" => reset(w["nextResetTime"])
          }
          |> Map.merge(zai_window(w))
        end)

      normalize(%{"observed_at" => now, "source" => "zai_quota_api", "windows" => windows}, now)
    end
  end

  def zai(_, _), do: {:error, :invalid_quota_observation}

  # The provider's published quota query identifies the token allowance as
  # five hours. Preserve only that recognized shape, never infer the duration
  # of an unfamiliar unit or an additional monthly/model allowance.
  defp zai_window(%{"unit" => 3, "number" => 5}),
    do: %{"duration_seconds" => 18_000, "bucket" => "tokens"}

  defp zai_window(_), do: %{}
  defp reset(value) when is_integer(value) and value > 10_000_000_000, do: div(value, 1000)
  defp reset(value), do: value
end
