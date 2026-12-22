defmodule Ixway.Gateway.LatencyPredictor do
  @moduledoc """
  ETS-only inference for an accepted learned latency model.

  Training, evaluation, and persistence live under `Ixway.Latency` and may
  touch Postgres. This module deliberately cannot: `Saturation` calls it on
  the request path. A missing or malformed model returns the analytic value
  supplied by the caller, making model failure a routing no-op.
  """

  alias Ixway.Latency.GradientBoostedStumps

  @table __MODULE__.Models

  @doc false
  @spec ensure_table() :: :ok
  def ensure_table do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Copies one accepted model and its evaluation evidence into ETS."
  @spec put(backend_id :: String.t(), model :: map(), evidence :: map()) :: :ok
  def put(backend_id, model, evidence) when is_binary(backend_id) and is_map(model) do
    ensure_table()
    :ets.insert(@table, {backend_id, model, evidence})
    :ok
  end

  @doc "Removes a backend's model after a rejected or insufficient evaluation."
  @spec delete(String.t()) :: :ok
  def delete(backend_id) do
    ensure_table()
    :ets.delete(@table, backend_id)
    :ok
  end

  @doc "Returns learned milliseconds, or the analytic fallback on any failure."
  @spec predict_ms(String.t(), map(), non_neg_integer() | :unknown) ::
          {non_neg_integer() | :unknown, :learned | :analytic}
  def predict_ms(backend_id, features, analytic) do
    case :ets.lookup(@table, backend_id) do
      [{^backend_id, model, _evidence}] ->
        case GradientBoostedStumps.predict(model, features) do
          {:ok, prediction} -> {round(prediction), :learned}
          {:error, _reason} -> {analytic, :analytic}
        end

      [] ->
        {analytic, :analytic}
    end
  rescue
    ArgumentError -> {analytic, :analytic}
  end

  @doc "Evaluation evidence for the active model, when one is loaded."
  @spec evidence(String.t()) :: map() | nil
  def evidence(backend_id) do
    case :ets.lookup(@table, backend_id) do
      [{^backend_id, _model, evidence}] -> evidence
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc false
  @spec reset() :: :ok
  def reset do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
  end
end
