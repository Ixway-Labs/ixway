defmodule Ixway.Gateway.RoutingScorer do
  @moduledoc """
  Accepted-artifact-only, ETS-resident ranking for intent candidates.

  The scorer is deliberately linear and deterministic. It is activated only
  by session-split held-out evidence that beats declared order; every failure
  returns `:fallback`, leaving the router's declared candidate order intact.
  """

  use GenServer

  alias Ixway.Gateway.{FleetDepth, InFlight}

  @table __MODULE__.Artifacts
  @min_test_samples 50

  @doc "Starts the owner of accepted per-intent ranking models."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    ensure_table()

    Application.get_env(:ixway, __MODULE__, [])
    |> Keyword.get(:artifacts, [])
    |> Enum.each(fn %{artifact: artifact, evidence: evidence} -> put(artifact, evidence) end)

    {:ok, %{}}
  end

  @doc "Validates the model and held-out evidence before making the scorer available."
  @spec put(map(), map()) ::
          :ok
          | {:error,
             :rejected
             | :wrong_split
             | :insufficient_samples
             | :no_held_out_win
             | :stale
             | :malformed
             | :non_finite}
  def put(artifact, evidence) when is_map(artifact) and is_map(evidence) do
    with :ok <- validate_evidence(evidence),
         :ok <- validate_artifact(artifact) do
      ensure_table()
      :ets.insert(@table, {artifact.intent, artifact, evidence})
      :ok
    end
  end

  @doc "Scores the supplied eligible candidates or leaves their ordering to the router on fallback."
  @spec rank(String.t(), [map()], map()) :: {:ranked, [map()], map()} | :fallback
  def rank(intent, candidates, request_features) do
    with [{^intent, artifact, _evidence}] <- :ets.lookup(@table, intent),
         :gt <- DateTime.compare(artifact.expires_at, DateTime.utc_now()),
         scored <- score_candidates(candidates, request_features, artifact),
         true <- scored != [],
         [{_first_target, first_score} | _] <- scored,
         {_declared_target, declared_score} <-
           Enum.find(scored, fn {target, _} -> target == hd(candidates) end),
         true <- first_score - declared_score >= artifact.threshold do
      ranked = Enum.map(scored, &elem(&1, 0))

      replay = %{
        feature_values: request_features,
        artifact_generation: artifact.generation,
        threshold: artifact.threshold,
        scores: Enum.map(scored, fn {target, score} -> %{target: target, score: score} end),
        fallback: hd(candidates)
      }

      {:ranked, ranked, replay}
    else
      _ -> :fallback
    end
  rescue
    ArgumentError -> :fallback
  end

  defp score_candidates(candidates, request_features, artifact) do
    candidates
    |> Enum.with_index()
    |> Enum.map(fn {target, index} ->
      features =
        request_features
        |> Map.put(:declared_rank, index)
        |> Map.put(:inflight, depth(target.backend))

      bias = Map.get(artifact.target_bias, target_key(target), 0.0)

      score =
        Enum.reduce(artifact.weights, bias, fn {name, weight}, total ->
          total + weight * numeric_feature(features, name)
        end)

      {target, score}
    end)
    |> Enum.sort_by(fn {target, score} -> {-score, target.backend, target.model} end)
  end

  defp depth(backend_id), do: InFlight.depth(backend_id) + FleetDepth.remote_depth(backend_id)

  defp numeric_feature(features, name) do
    value = Map.get(features, String.to_existing_atom(name), 0)
    if is_number(value), do: value * 1.0, else: 0.0
  rescue
    ArgumentError -> 0.0
  end

  defp target_key(target), do: target.backend <> ":" <> target.model

  defp validate_evidence(%{
         accepted: true,
         split: :session,
         test_samples: samples,
         ranked_score: ranked,
         baseline_score: baseline
       })
       when samples >= @min_test_samples and is_number(ranked) and is_number(baseline) and
              ranked > baseline,
       do: finite_evidence(ranked, baseline)

  defp validate_evidence(%{accepted: accepted}) when accepted != true, do: {:error, :rejected}
  defp validate_evidence(%{split: split}) when split != :session, do: {:error, :wrong_split}

  defp validate_evidence(%{test_samples: samples}) when samples < @min_test_samples,
    do: {:error, :insufficient_samples}

  defp validate_evidence(%{ranked_score: ranked, baseline_score: baseline})
       when ranked <= baseline,
       do: {:error, :no_held_out_win}

  defp validate_evidence(_evidence), do: {:error, :malformed}

  defp finite_evidence(ranked, baseline) do
    if finite?(ranked) and finite?(baseline), do: :ok, else: {:error, :non_finite}
  end

  defp validate_artifact(%{
         intent: intent,
         generation: generation,
         threshold: threshold,
         expires_at: %DateTime{} = expires_at,
         weights: weights,
         target_bias: target_bias
       })
       when is_binary(intent) and is_binary(generation) do
    with :ok <- current?(expires_at),
         :ok <- numeric_artifact?(threshold, weights, target_bias) do
      finite_artifact?(threshold, weights, target_bias)
    end
  end

  defp validate_artifact(_artifact), do: {:error, :malformed}

  defp current?(expires_at) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt,
      do: :ok,
      else: {:error, :stale}
  end

  defp numeric_artifact?(threshold, weights, target_bias) do
    if is_number(threshold) and is_map(weights) and is_map(target_bias) and
         numeric_map?(weights) and numeric_map?(target_bias),
       do: :ok,
       else: {:error, :malformed}
  end

  defp finite_artifact?(threshold, weights, target_bias) do
    if finite_tree?(%{threshold: threshold, weights: weights, target_bias: target_bias}),
      do: :ok,
      else: {:error, :non_finite}
  end

  defp finite_tree?(value) when is_number(value), do: finite?(value)

  defp finite_tree?(value) when is_map(value),
    do: Enum.all?(value, fn {_key, item} -> finite_tree?(item) end)

  defp finite_tree?(_value), do: true

  defp numeric_map?(value), do: Enum.all?(value, fn {_key, item} -> is_number(item) end)

  defp finite?(value) when is_integer(value), do: true
  defp finite?(value) when is_float(value), do: abs(value) < 1.0e308

  @doc "Removes accepted scoring artifacts from this node."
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
