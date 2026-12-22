defmodule Ixway.Latency.Trainer do
  @moduledoc """
  Trains latency models on a sliding window of settled traffic and activates
  only a model that beats the analytic estimator on held-out history.

  This module owns every Postgres interaction in the learned-latency path.
  The request path sees only `Ixway.Gateway.LatencyPredictor`, whose accepted
  models are copied into ETS at boot and after a successful run.
  """

  use GenServer

  import Ecto.Query

  alias Ixway.Gateway.LatencyPredictor
  alias Ixway.Latency.{Evaluation, ModelEvaluation}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing
  alias Ixway.Repo

  @window_days 30

  @doc "Starts periodic training and activation of latency models from settled traffic."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    LatencyPredictor.ensure_table()
    warm()
    {:ok, %{}}
  end

  @doc "Loads each backend's latest evaluation, accepting only an accepted latest row."
  @spec warm() :: :ok
  def warm do
    LatencyPredictor.reset()

    ModelEvaluation
    |> order_by([m], asc: m.backend_id, desc: m.inserted_at, desc: m.id)
    |> Repo.all()
    |> Enum.uniq_by(& &1.backend_id)
    |> Enum.filter(& &1.accepted)
    |> Enum.each(fn row ->
      LatencyPredictor.put(row.backend_id, row.model, evidence(row))
    end)

    :ok
  end

  @doc "Trains every backend represented in the current sliding window."
  @spec train_all(keyword()) :: [{String.t(), {:ok, ModelEvaluation.t()} | {:error, term()}}]
  def train_all(opts \\ []) do
    {window_start, window_end} = window(opts)

    backend_ids =
      Repo.all(
        from r in RequestRecord,
          where: r.requested_at >= ^window_start and r.requested_at < ^window_end,
          where: not is_nil(r.backend_id),
          distinct: true,
          select: r.backend_id
      )

    Enum.map(
      backend_ids,
      &{&1, train_backend(&1, Keyword.put(opts, :window, {window_start, window_end}))}
    )
  end

  @doc "Latest append-only evaluation for each backend, accepted or rejected."
  @spec latest_evaluations() :: [ModelEvaluation.t()]
  def latest_evaluations do
    ModelEvaluation
    |> order_by([m], asc: m.backend_id, desc: m.inserted_at, desc: m.id)
    |> Repo.all()
    |> Enum.uniq_by(& &1.backend_id)
  end

  @doc "Trains and persists one backend's evaluation, activating only a winner."
  @spec train_backend(String.t(), keyword()) :: {:ok, ModelEvaluation.t()} | {:error, term()}
  def train_backend(backend_id, opts \\ []) when is_binary(backend_id) do
    {window_start, window_end} = Keyword.get_lazy(opts, :window, fn -> window(opts) end)
    samples = samples(backend_id, window_start, window_end)

    case Evaluation.run(samples, opts) do
      {:ok, result} ->
        row =
          Repo.insert!(%ModelEvaluation{
            backend_id: backend_id,
            algorithm_version: result.model["algorithm"],
            feature_schema: result.feature_schema,
            model: result.model,
            window_start: window_start,
            window_end: window_end,
            train_samples: result.train_samples,
            test_samples: result.test_samples,
            analytic_mape: result.analytic_mape,
            learned_mape: result.learned_mape,
            accepted: result.accepted?
          })

        if row.accepted do
          LatencyPredictor.put(backend_id, row.model, evidence(row))
        else
          LatencyPredictor.delete(backend_id)
        end

        {:ok, row}

      {:error, reason} ->
        LatencyPredictor.delete(backend_id)
        {:error, reason}
    end
  end

  @doc "The recorded TTFT/feature/analytic triples used by the evaluation."
  @spec samples(String.t(), DateTime.t(), DateTime.t()) :: [map()]
  def samples(backend_id, window_start, window_end) do
    Repo.all(
      from r in RequestRecord,
        where: r.backend_id == ^backend_id,
        where: r.requested_at >= ^window_start and r.requested_at < ^window_end,
        where: r.status == "ok" and not is_nil(r.first_byte_at),
        order_by: [asc: r.requested_at, asc: r.id],
        select: %{
          id: type(r.id, Ecto.UUID),
          requested_at: r.requested_at,
          first_byte_at: r.first_byte_at,
          inflight: r.inflight_at_dispatch,
          total_input_tokens: r.total_input_tokens,
          usage: r.usage,
          routing_decision: r.routing_decision
        }
    )
    |> Enum.flat_map(&sample(&1, backend_id))
  end

  defp sample(row, backend_id) do
    state = candidate_state(row.routing_decision, backend_id)
    analytic = analytic_prediction(state)

    if is_number(analytic) do
      input = row.total_input_tokens || Pricing.total_input(row.usage)

      features =
        Map.merge(
          %{
            "input_tokens" => input,
            "queue_depth" => row.inflight,
            "running_requests" => row.inflight,
            "kv_usage" => nil,
            "prefix_cache_match" => nil,
            "in_flight_input_tokens" => nil
          },
          (state && state["latency_features"]) || %{}
        )

      [
        %{
          id: row.id,
          requested_at: row.requested_at,
          features: features,
          actual_ms: max(DateTime.diff(row.first_byte_at, row.requested_at, :millisecond), 0),
          analytic_ms: analytic
        }
      ]
    else
      []
    end
  end

  defp candidate_state(%{"candidate_states" => states}, backend_id) when is_list(states),
    do: Enum.find(states, &(&1["backend"] == backend_id))

  defp candidate_state(_decision, _backend_id), do: nil

  # Before learned latency prediction, `predicted_wait_ms` held the analytic
  # estimator and there was no source field. Now it may be learned, so it is
  # a baseline only when the snapshot explicitly says analytic (or predates
  # the field).
  defp analytic_prediction(%{"analytic_wait_ms" => value}) when is_number(value), do: value

  defp analytic_prediction(%{"prediction_source" => source, "predicted_wait_ms" => value})
       when source in [nil, "analytic"] and is_number(value),
       do: value

  defp analytic_prediction(%{"predicted_wait_ms" => value} = state)
       when is_number(value) and not is_map_key(state, "prediction_source"),
       do: value

  defp analytic_prediction(_state), do: nil

  defp window(opts) do
    window_end = Keyword.get(opts, :now, DateTime.utc_now())
    days = Keyword.get(opts, :window_days, @window_days)
    {DateTime.add(window_end, -days, :day), window_end}
  end

  defp evidence(row) do
    %{
      evaluation_id: row.id,
      learned_mape: row.learned_mape,
      analytic_mape: row.analytic_mape,
      train_samples: row.train_samples,
      test_samples: row.test_samples,
      window_start: row.window_start,
      window_end: row.window_end
    }
  end
end
