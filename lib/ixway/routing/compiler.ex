defmodule Ixway.Routing.Compiler do
  @moduledoc """
  Deterministic economic plan compiler. Inputs are declared performance profiles,
  effective-dated prices and a fleet snapshot, never inferred quality scores.
  The finite input/output grid uses upper bounds; out-of-grid requests decline.
  All arithmetic, sorting and price resolution happens off the request path.
  Unknown cost or performance makes the whole plan unavailable, never free.
  """

  alias Ixway.Gateway.{Fallback, Intent}

  @inputs [1_024, 8_192, 65_536, 1_048_576]
  @outputs [256, 2_048, 8_192, 65_536]

  @doc "Identifies a target by its backend and model."
  @spec key(map()) :: String.t()
  def key(target), do: target.backend <> "/" <> target.model

  @doc "Fingerprints primary targets and the policy inputs that affect economic placement."
  @spec signature(map()) :: String.t()
  def signature(intent) do
    {Fallback.primary_targets(intent), intent.strategy, intent.capability, intent.residency,
     intent.max_cost_per_mtok, intent.latency}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc "Builds a finite plan for the supplied interval or rejects incomplete cost and performance evidence."
  @spec compile(map(), [map()], integer(), integer()) :: {:ok, map()} | {:error, atom()}
  def compile(intent, facts, start, stop) do
    if valid_facts?(intent, facts) and start < stop do
      {_module, opts} = intent.strategy
      latency_weight = Keyword.get(opts, :latency_usd_per_second, 0.0)
      slo = Intent.slo_ms(intent)

      buckets =
        for priority <- ["interactive", "batch"], input <- @inputs, output <- @outputs do
          scores =
            facts
            |> Enum.map(&score(&1, input, output, priority, latency_weight, slo))
            |> Enum.sort_by(
              &{not &1["account_available"], &1["slo_breach"], &1["score"],
               &1["target"]["backend"], &1["target"]["model"]}
            )

          %{
            "priority" => priority,
            "input" => input,
            "output" => output,
            "slo_ms" => slo,
            "latency_usd_per_second" => latency_weight,
            "scores" => scores
          }
        end

      plan = %{
        "version" => 1,
        "intent" => intent.name,
        "signature" => signature(intent),
        "valid_from" => start,
        "valid_until" => stop,
        "facts" => facts,
        "buckets" => buckets,
        "objective" => "declared_cost_plus_latency",
        "latency_usd_per_second" => latency_weight
      }

      generation =
        plan |> :erlang.term_to_binary([:deterministic]) |> then(&:crypto.hash(:sha256, &1))

      {:ok, Map.put(plan, "generation", Base.encode16(generation, case: :lower))}
    else
      {:error, :incomplete_facts}
    end
  end

  defp valid_facts?(intent, facts) do
    primary = Fallback.primary_targets(intent)
    targets = Enum.map(primary, &%{"backend" => &1.backend, "model" => &1.model})

    Enum.sort(Enum.map(facts, & &1["target"])) == Enum.sort(targets) and
      length(Enum.uniq_by(primary, &key/1)) == length(targets) and
      Enum.all?(facts, &complete?/1)
  end

  defp score(fact, input, output, priority, latency_weight, slo) do
    seconds = fact["ttft_ms"] / 1_000 + output / fact["output_tps"]
    dollars = cost(fact, input, output, seconds)
    wait_key = if priority == "batch", do: "batch_queue_wait_ms", else: "queue_wait_ms"
    wait = Map.get(fact, wait_key, fact["queue_wait_ms"]) / 1_000

    %{
      "target" => fact["target"],
      "account_available" =>
        Map.get(
          fact,
          if(priority == "batch", do: "batch_account_available", else: "account_available"),
          true
        ),
      "codex_account_id" => fact["codex_account_id"],
      "slo_breach" => is_integer(slo) and fact["ttft_ms"] + wait * 1_000 > slo,
      "ttft_ms" => fact["ttft_ms"] + wait * 1_000,
      "cost_usd" => dollars,
      "latency_ms" => (seconds + wait) * 1_000,
      "score" => dollars + latency_weight * (seconds + wait)
    }
  end

  defp complete?(fact) do
    is_number(fact["ttft_ms"]) and is_number(fact["output_tps"]) and fact["output_tps"] > 0 and
      is_number(fact["queue_wait_ms"]) and
      cost_known?(fact)
  end

  @doc """
  Whether a fact carries a cost the plan can use: a ChatGPT account's
  request cost, a declared `marginal_usd_per_second`, or input and output
  prices. A keyed subscription needs an explicit request cost. Readiness asks this too, so it
  names a model the plan would refuse.
  """
  @spec cost_known?(fact :: map()) :: boolean()
  def cost_known?(%{"subscription_backend" => _} = fact), do: is_number(fact["request_cost_usd"])

  def cost_known?(%{"codex_account_id" => _} = fact), do: is_number(fact["request_cost_usd"])

  def cost_known?(fact),
    do:
      is_number(fact["marginal_usd_per_second"]) or
        (is_number(fact["input_per_mtok"]) and is_number(fact["output_per_mtok"]))

  defp cost(%{"subscription_backend" => _, "request_cost_usd" => cost}, _, _, _), do: cost
  defp cost(%{"codex_account_id" => _, "request_cost_usd" => cost}, _, _, _), do: cost

  defp cost(%{"marginal_usd_per_second" => rate}, _input, _output, seconds) when is_number(rate),
    do: rate * seconds

  defp cost(fact, input, output, _seconds),
    do: (input * fact["input_per_mtok"] + output * fact["output_per_mtok"]) / 1_000_000
end
