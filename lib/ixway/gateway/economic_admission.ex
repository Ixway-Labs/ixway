defmodule Ixway.Gateway.EconomicAdmission do
  @moduledoc """
  Evidence-gated predictive displacement admission.

  This is intentionally separate from `Ixway.Gateway.Admission`, the resource
  shed valve. Missing evidence always admits; an accepted artifact may admit,
  briefly queue, or economically refuse after the request has been parsed.
  """

  use GenServer

  @table __MODULE__.Artifact
  @priorities [:critical, :interactive, :batch]
  @min_strata 3
  @min_samples_per_stratum 50

  @doc "Starts the owner of the local displacement model."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    ensure_table()

    case Application.get_env(:ixway, __MODULE__, [])[:artifact] do
      %{artifact: artifact, evidence: evidence} -> put(artifact, evidence)
      _ -> :ok
    end

    {:ok, %{}}
  end

  @doc "Checks the artifact and its evidence before publishing it to the request path."
  @spec put(map(), map()) :: :ok | {:error, atom()}
  def put(artifact, evidence) do
    with :ok <- validate_evidence(evidence),
         :ok <- validate_artifact(artifact) do
      ensure_table()
      :ets.insert(@table, {:active, artifact, evidence})
      :ok
    end
  end

  @doc "Evaluates displacement risk and admits the request when no accepted model is available."
  @spec decide(map()) :: {:admit, map()} | {:queue, non_neg_integer(), map()} | {:refuse, map()}
  def decide(features) do
    case active_artifact() do
      {:ok, artifact} -> decide_with(artifact, features)
      :error -> {:admit, fallback_decision(features)}
    end
  end

  defp decide_with(artifact, features) do
    priority = normalize_priority(features[:priority])
    raw = prediction(artifact.coefficients, features)
    score = raw * Map.fetch!(artifact.class_weights, priority)

    decision = %{
      verdict: nil,
      objective: artifact.objective,
      priority: priority,
      feature_values: features,
      artifact_generation: artifact.generation,
      score: score,
      queue_threshold: artifact.queue_threshold,
      refuse_threshold: artifact.refuse_threshold,
      fallback: :admit,
      reason: :learned_displacement
    }

    cond do
      score >= artifact.refuse_threshold ->
        {:refuse, %{decision | verdict: :refuse}}

      score >= artifact.queue_threshold ->
        {:queue, artifact.queue_ms, %{decision | verdict: :queue}}

      true ->
        {:admit, %{decision | verdict: :admit}}
    end
  end

  defp prediction(coefficients, features) do
    coefficients.base + coefficients.inflight * numeric(features[:inflight]) +
      coefficients.input_tokens * numeric(features[:input_tokens])
  end

  defp fallback_decision(features) do
    %{
      verdict: :admit,
      objective: :weighted_slo_breach_cost,
      feature_values: features,
      artifact_generation: nil,
      threshold: nil,
      score: nil,
      fallback: :admit,
      reason: :artifact_unavailable
    }
  end

  @doc "Orders a queue with bounded aging so old batch work cannot starve."
  @spec order_waiters([map()], integer()) :: [map()]
  def order_waiters(waiters, now_ms) do
    Enum.sort_by(waiters, fn waiter ->
      waited_seconds = max(now_ms - waiter.enqueued_at_ms, 0) / 1_000
      {base_priority(waiter.priority) - waited_seconds / 10, waiter.enqueued_at_ms}
    end)
  end

  @doc "Removes a disconnected/cancelled waiter before it can be admitted."
  @spec cancel([map()], term()) :: [map()]
  def cancel(waiters, ref), do: Enum.reject(waiters, &(&1.ref == ref))

  @doc "Combines node-local depth with known peer soft state; unknown is never idle."
  @spec total_depth(non_neg_integer(), map()) :: non_neg_integer()
  def total_depth(local, peers) do
    Enum.reduce(peers, local, fn
      {_node, depth}, total when is_integer(depth) and depth >= 0 -> total + depth
      {_node, :unknown}, total -> total
    end)
  end

  defp base_priority(:critical), do: 0
  defp base_priority(:interactive), do: 1
  defp base_priority(:batch), do: 2

  defp normalize_priority(priority) when priority in @priorities, do: priority
  defp normalize_priority(_priority), do: :interactive

  defp numeric(value) when is_number(value), do: value * 1.0
  defp numeric(_value), do: 0.0

  defp validate_evidence(%{latency_model_accepted: accepted}) when accepted != true,
    do: {:error, :latency_not_accepted}

  defp validate_evidence(%{accepted: accepted}) when accepted != true,
    do: {:error, :rejected}

  defp validate_evidence(%{split: split}) when split != :session,
    do: {:error, :wrong_split}

  defp validate_evidence(%{
         accepted: true,
         latency_model_accepted: true,
         split: :session,
         objective_score: objective,
         baseline_score: baseline,
         strata: strata
       }) do
    cond do
      not is_number(objective) or not is_number(baseline) ->
        {:error, :malformed_evidence}

      not valid_strata?(strata) ->
        {:error, :insufficient_strata}

      objective <= baseline ->
        {:error, :no_held_out_win}

      true ->
        :ok
    end
  end

  defp validate_evidence(_evidence), do: {:error, :malformed_evidence}

  defp valid_strata?(strata) when is_list(strata) do
    length(strata) >= @min_strata and
      Enum.all?(strata, fn
        %{samples: samples} when is_integer(samples) -> samples >= @min_samples_per_stratum
        _stratum -> false
      end)
  end

  defp valid_strata?(_strata), do: false

  defp validate_artifact(%{
         generation: generation,
         objective: :weighted_slo_breach_cost,
         expires_at: %DateTime{} = expires_at,
         coefficients: coefficients,
         class_weights: class_weights,
         queue_threshold: queue,
         refuse_threshold: refuse,
         queue_ms: queue_ms
       })
       when is_binary(generation) do
    with :ok <- artifact_current?(expires_at),
         :ok <- valid_thresholds?(queue, refuse, queue_ms),
         :ok <- valid_class_weights?(class_weights) do
      valid_coefficients?(coefficients)
    end
  end

  defp validate_artifact(_artifact), do: {:error, :malformed_artifact}

  defp artifact_current?(expires_at) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt,
      do: :ok,
      else: {:error, :stale}
  end

  defp valid_thresholds?(queue, refuse, queue_ms) do
    if is_number(queue) and is_number(refuse) and queue < refuse and is_integer(queue_ms) and
         queue_ms >= 0 and queue_ms <= 1_000,
       do: :ok,
       else: {:error, :malformed_artifact}
  end

  defp valid_class_weights?(weights) when is_map(weights) do
    if Enum.all?(@priorities, &is_number(weights[&1])),
      do: :ok,
      else: {:error, :malformed_artifact}
  end

  defp valid_class_weights?(_weights), do: {:error, :malformed_artifact}

  defp valid_coefficients?(coefficients) when is_map(coefficients) do
    if Enum.all?([:base, :inflight, :input_tokens], &is_number(coefficients[&1])),
      do: :ok,
      else: {:error, :malformed_artifact}
  end

  defp valid_coefficients?(_coefficients), do: {:error, :malformed_artifact}

  defp active_artifact do
    case :ets.lookup(@table, :active) do
      [{:active, artifact, _evidence}] ->
        if DateTime.compare(artifact.expires_at, DateTime.utc_now()) == :gt,
          do: {:ok, artifact},
          else: :error

      [] ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Clears the active displacement model so subsequent requests use ordinary admission."
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
  end

  defp ensure_table do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ok
  rescue
    ArgumentError -> :ok
  end
end
