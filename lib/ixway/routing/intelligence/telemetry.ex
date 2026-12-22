defmodule Ixway.Routing.Intelligence.Telemetry do
  @moduledoc "Bounded metric labels for request-path routing and deferred judgment stages."
  alias Ixway.Metrics

  @doc "Counts the verdict and records available judgment stage durations in seconds."
  @spec judgment(map()) :: :ok
  def judgment(row) do
    Metrics.inc("ixway_system_one_judgments_total",
      purpose: row.purpose,
      verdict: row.verdict,
      source: row.source
    )

    for stage <-
          ~w(settlement_delay_ms queue_wait_ms preparation_ms judge_ms persistence_ms source_to_judgment_ms),
        value = row.timings[stage],
        is_number(value) do
      Metrics.observe(
        "ixway_system_one_stage_seconds",
        [stage: stage, purpose: row.purpose],
        value / 1_000
      )
    end

    :ok
  end

  @doc "Records bounded routing decision metrics when evidence is available."
  @spec routing(map()) :: :ok
  def routing(decision) when is_map(decision) do
    features = Map.get(decision, :feature_values, %{})

    if is_number(features[:routing_us]),
      do: Metrics.observe("ixway_gateway_routing_seconds", [], features[:routing_us] / 1_000_000)

    if record = features[:system_one_observer] do
      outcome =
        cond do
          record["dispatch_changed"] -> "changed"
          record["applied"] -> "applied"
          true -> "observed"
        end

      Metrics.inc("ixway_system_one_decisions_total", arm: record["arm"], outcome: outcome)
    end

    :ok
  end

  def routing(_), do: :ok
end
