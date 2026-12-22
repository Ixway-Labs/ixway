defmodule Ixway.Observe.Routing.Classifier.Forecasts do
  @moduledoc """
  Reads and writes the offline forecasts ADR-0091 decision 1 stores.

  A forecast is identified by six things, and all six are the key:
  the client-asserted `session_id`, the `intent` whose decisions are being
  evaluated, the prompt and card revisions, the judge `model`, and the
  `ask_revision` of the projection that produced the text the judge read
  (`Ixway.Gateway.Routing.Classifier.Ask.ask_revision/0`). A changed prompt,
  a rewritten card or a corrected projection is a different key by
  construction, so a forecast can never answer for text nobody wrote — which
  is ADR-0089 decision 2's revision discipline, applied to the evaluator's
  own inputs, and the projection joined it in that record's
  correction.

  `mix ixway.classifier.forecast` writes; `Ixway.Observe.Routing.Eval` reads,
  once per run rather than once per decision. Nothing on the request path
  touches either side: the strategy's own per-session verdict lives in ETS
  (`Ixway.Gateway.Routing.Classifier.Cache`) and this table is evaluation
  data.
  """

  import Ecto.Query

  alias Ixway.Observe.Routing.Classifier.ForecastRecord
  alias Ixway.Repo

  @typedoc """
  Everything but the session: the five values that make two forecasts
  comparable, resolved from the classifier's effective strategy options and
  the projector's declared revision.
  """
  @type key :: %{
          intent: String.t(),
          prompt_revision: String.t(),
          card_revision: String.t(),
          model: String.t(),
          ask_revision: String.t()
        }

  @doc """
  Records one forecast, or recognises one already held under the same key.

  `{:ok, :duplicate}` rather than an error on a conflict: the task skips
  sessions it already holds before it calls the judge, and this is the guard
  against two runs racing each other — a second write must not raise out of a
  backfill that has already spent the money.
  """
  @spec put(key(), session_id :: String.t(), attrs :: map()) ::
          {:ok, :created} | {:ok, :duplicate}
  def put(%{} = key, session_id, %{p_solve: p_solve} = attrs) when is_binary(session_id) do
    now = DateTime.utc_now()

    row = %{
      id: Ecto.UUID.generate(),
      session_id: session_id,
      intent: key.intent,
      prompt_revision: key.prompt_revision,
      card_revision: key.card_revision,
      model: key.model,
      ask_revision: key.ask_revision,
      p_solve: p_solve * 1.0,
      judge_request_id: Map.get(attrs, :judge_request_id),
      forecast_at: Map.get(attrs, :forecast_at, now),
      inserted_at: now,
      updated_at: now
    }

    {count, _returned} =
      Repo.insert_all(ForecastRecord, [row],
        on_conflict: :nothing,
        conflict_target:
          {:unsafe_fragment,
           "(session_id, intent, prompt_revision, card_revision, model, ask_revision)"}
      )

    if count == 1, do: {:ok, :created}, else: {:ok, :duplicate}
  end

  @doc "Whether a forecast is already held for this session under this key."
  @spec exists?(key(), session_id :: String.t()) :: boolean()
  def exists?(%{} = key, session_id) when is_binary(session_id) do
    Repo.exists?(from f in scoped(key), where: f.session_id == ^session_id)
  end

  @doc """
  Every forecast held under `key` for any of `session_ids`, by session.

  One query for the whole window: ADR-0091 decision 2 puts this lookup in
  front of a replay that runs per decision, and a per-decision read would be
  a query per row of the report.
  """
  @spec for_sessions(key(), [String.t()]) :: %{optional(String.t()) => ForecastRecord.t()}
  def for_sessions(_key, []), do: %{}

  def for_sessions(%{} = key, session_ids) when is_list(session_ids) do
    from(f in scoped(key), where: f.session_id in ^session_ids)
    |> Repo.all()
    |> Map.new(&{&1.session_id, &1})
  end

  @doc """
  The replay map a strategy that never ranked this decision is handed
  (ADR-0091 decision 2).

  String-keyed, because it stands in for one the settlement writer would have
  round-tripped through JSONB, and the strategy's own `replay/4` reads it
  there. `source: "offline"` is the one thing that is not a re-derivation of
  the record: it says the forecast was made after the fact, by
  `mix ixway.classifier.forecast`, rather than by the decision itself. The
  strategy stays pure — it is handed a replay, as ADR-0085 decision 1
  requires, and does not know where it came from.

  `ask_revision` is on it for the reason the live strategy puts it on every
  decision it records: a reader of either has to be able to tell which
  projection of the ask the number in front of them was forecast from.
  """
  @spec replay_map(ForecastRecord.t(), threshold :: float()) :: map()
  def replay_map(%ForecastRecord{} = forecast, threshold) do
    %{
      "feature_values" => %{
        "p_solve" => forecast.p_solve,
        "source" => "offline",
        "threshold" => threshold,
        "ask_revision" => forecast.ask_revision
      }
    }
  end

  @doc """
  The judge's bill for `forecasts`, joined to the ledger rows they name.

  ADR-0091 decision 4, and ADR-0089 decision 8 underneath it: the sum is
  `nil` — not zero — as soon as one forecast cannot be priced, because a
  local judge with no price reads as unpriced and a saving stated next to a
  free judge is the claim the netting rule exists to refuse. A forecast with
  no `judge_request_id`, one whose ledger row has not committed, and one the
  ledger recorded without a cost are the same finding and are counted
  together.
  """
  @spec cost([ForecastRecord.t()]) :: %{
          rows: non_neg_integer(),
          priced: non_neg_integer(),
          unpriced: non_neg_integer(),
          usd: Decimal.t() | nil
        }
  def cost(forecasts) when is_list(forecasts) do
    ids = for %{judge_request_id: id} <- forecasts, is_binary(id), do: id
    costs = ledger_costs(ids)

    {priced, total} =
      Enum.reduce(forecasts, {0, Decimal.new(0)}, fn forecast, {priced, total} ->
        case Map.get(costs, forecast.judge_request_id) do
          nil -> {priced, total}
          cost -> {priced + 1, Decimal.add(total, cost)}
        end
      end)

    rows = length(forecasts)
    unpriced = rows - priced

    %{
      rows: rows,
      priced: priced,
      unpriced: unpriced,
      usd: if(unpriced == 0, do: total)
    }
  end

  defp ledger_costs([]), do: %{}

  defp ledger_costs(ids) do
    from(r in "gateway_requests",
      where: r.id in type(^ids, {:array, Ecto.UUID}),
      where: not is_nil(r.cost_usd),
      select: {type(r.id, Ecto.UUID), type(r.cost_usd, :decimal)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp scoped(key) do
    from f in ForecastRecord,
      where:
        f.intent == ^key.intent and f.prompt_revision == ^key.prompt_revision and
          f.card_revision == ^key.card_revision and f.model == ^key.model and
          f.ask_revision == ^key.ask_revision
  end
end
