defmodule Ixway.Economics.Advice do
  @moduledoc "Short-lived deterministic compaction advice. The caller owns summaries and task quality."
  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.BillingPolicy

  @doc "Compares the least expensive original estimate with the most expensive compacted one after intervention costs."
  @spec evaluate(claims :: map(), params :: map()) :: {:ok, map()} | {:error, atom()}
  def evaluate(claims, params) do
    with true <- valid_count?(params["input_tokens"]),
         true <- valid_count?(params["after_input_tokens"]),
         true <- valid_count?(params["expected_output_tokens"] || 0),
         true <- params["after_input_tokens"] < params["input_tokens"],
         {:ok, summary} <- amount(params["summary_cost_usd"]),
         {:ok, intervention} <- amount(params["decision_cost_usd"] || "0"),
         {:ok, minimum} <- amount(params["minimum_savings_usd"] || "0"),
         {:ok, estimates} <- estimates(claims, params) do
      before = Enum.min_by(estimates, & &1.before, Decimal).before
      after_cost = Enum.max_by(estimates, & &1.after, Decimal).after
      net = before |> Decimal.sub(after_cost) |> Decimal.sub(summary) |> Decimal.sub(intervention)
      recommend = Decimal.compare(net, minimum) == :gt

      {:ok,
       %{
         "schema_version" => "1",
         "recommendation" => if(recommend, do: "compact_now", else: "keep"),
         "reason" => "modeled_net_cost",
         "estimated_net_savings_usd" => Decimal.to_string(net, :normal),
         "request_fingerprint" => claims["request"],
         "scope" => claims["route_version"],
         "quote_id" => claims["quote_id"],
         "expires_at" => claims["expires_at"],
         "assumptions" => %{
           "token_counts" => "caller_estimates",
           "cache" => "uncached",
           "summary_cost" => "caller_estimate",
           "quality" => "unevaluated",
           "requires_new_quote_after_compaction" => true
         }
       }}
    else
      {:error, :unknown_economics} ->
        {:ok,
         %{
           "recommendation" => "unknown",
           "reason" => "incomplete_tariff",
           "scope" => claims["route_version"],
           "expires_at" => claims["expires_at"]
         }}

      _ ->
        {:error, :invalid_advice_request}
    end
  end

  defp estimates(claims, params) do
    terms = claims["terms"]

    Enum.reduce_while(claims["targets"], {:ok, []}, fn target, {:ok, acc} ->
      with {:ok, tariff} <-
             Tariffs.fetch(
               target,
               DateTime.utc_now(),
               claims["billing_scope"] || BillingPolicy.scope(nil)
             ),
           %{unpriced: false, cost_usd: before} <-
             Tariff.estimate(
               tariff,
               params["input_tokens"],
               params["expected_output_tokens"] || 0,
               terms
             ),
           %{unpriced: false, cost_usd: after_cost} <-
             Tariff.estimate(
               tariff,
               params["after_input_tokens"],
               params["expected_output_tokens"] || 0,
               terms
             ) do
        {:cont, {:ok, [%{before: before, after: after_cost} | acc]}}
      else
        _ -> {:halt, {:error, :unknown_economics}}
      end
    end)
  end

  defp valid_count?(n), do: is_integer(n) and n in 0..10_000_000

  defp amount(v) when is_binary(v) and byte_size(v) <= 32 do
    case Decimal.parse(v) do
      {%Decimal{coef: coef, exp: exp} = d, ""} when is_integer(coef) and exp in -18..18 ->
        if Decimal.compare(d, 0) != :lt and Decimal.compare(d, 1_000_000) != :gt,
          do: {:ok, d},
          else: :error

      _ ->
        :error
    end
  end

  defp amount(_), do: :error
end
