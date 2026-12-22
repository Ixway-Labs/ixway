defmodule Ixway.Observe.RoutingFeedback do
  @moduledoc """
  Append-only outcomes recorded against a routing decision (ADR-0085
  decision 5).

  `POST /v1/ixway/feedback` names a `decision_id` — the identity the gateway
  minted for one routing decision and disclosed in `x-ixway-decision-id` —
  and an outcome in a three-value vocabulary. The row carries the
  authenticating `virtual_key_id`, and that pair is the whole of its scope:
  nothing a client says can move a decision it did not make.

  ## Matched at read time, never at write time

  The write does not look the decision up, and that is the decision, not an
  omission. Settlement batches: a client that reads `x-ixway-decision-id` off
  a response and posts an outcome a second later is racing the batcher, and
  refusing an id that has not landed yet would refuse legitimate feedback for
  a reason the client cannot see or fix. So a row is accepted on its own
  shape alone, and `for_decisions/2` is where it meets a request —
  `(decision_id, virtual_key_id)`, both halves. Feedback naming a real
  decision under the wrong key matches nothing and is counted as unmatched by
  `Ixway.Observe.Routing.Eval` rather than silently attributed.

  ## Idempotency is optional, and the index says so

  A client may send an `idempotency_key`; a replay of the same key under the
  same virtual key answers `duplicate` and writes nothing. A client that
  sends none gets append-only behaviour — two identical outcomes are two
  rows, because two people saying the same thing is data. That is why the
  unique index is partial and why `insert/1` names the same predicate in its
  conflict target: without it, Postgres has no index to resolve the conflict
  against and the insert raises.

  It lives in `Ixway.Observe.*` for `Ixway.Observe.Routing`'s reason — it
  reads and writes Postgres, and `Ixway.Gateway.*` may not (`.reach.exs`).
  The controller that calls it is the same layer as key minting.
  """

  import Ecto.Query

  alias Ixway.Observe.RoutingFeedbackRecord
  alias Ixway.Repo

  @outcomes ~w(success failure partial)
  @sources ~w(human deterministic model_judge)
  @default_source "human"

  @label_bytes 128
  @comment_bytes 2_048
  @idempotency_bytes 128

  @conflict_target {:unsafe_fragment,
                    "(virtual_key_id, idempotency_key) WHERE idempotency_key IS NOT NULL"}

  @type feedback :: %{
          decision_id: String.t(),
          virtual_key_id: String.t(),
          outcome: String.t(),
          label: String.t() | nil,
          comment: String.t() | nil,
          source_kind: String.t(),
          received_at: DateTime.t()
        }

  @doc """
  Records one outcome against a decision, on behalf of `key`.

  `{:ok, :created}` wrote a row, `{:ok, :duplicate}` recognised an
  idempotency key it already holds under this virtual key, and
  `{:error, fields}` names every field that failed at once — a client fixing
  a body should not have to discover its problems one round trip at a time.
  """
  @spec record(key :: Ixway.Gateway.Key.t(), params :: map()) ::
          {:ok, :created | :duplicate} | {:error, map()}
  def record(key, params) when is_map(params) do
    case validate(params) do
      {:ok, valid} ->
        insert(%{
          id: Ecto.UUID.generate(),
          decision_id: valid.decision_id,
          virtual_key_id: key.id,
          outcome: valid.outcome,
          label: valid.label,
          comment: valid.comment,
          source_kind: valid.source_kind,
          idempotency_key: valid.idempotency_key,
          received_at: DateTime.utc_now(),
          inserted_at: DateTime.utc_now()
        })

      {:error, fields} ->
        {:error, fields}
    end
  end

  @doc """
  Every feedback row filed against any of `decision_ids`.

  Both halves of the match come back — a caller pairs `(decision_id,
  virtual_key_id)` against the request rows itself, because the two answers
  "this key said the turn failed" and "some other key filed an outcome
  against a decision it did not make" are different findings and only the
  caller knows which requests it is holding. `:since` bounds by
  `received_at`.
  """
  @spec for_decisions([String.t()], keyword()) :: [feedback()]
  def for_decisions([], _opts), do: []

  def for_decisions(decision_ids, opts) when is_list(decision_ids) do
    query =
      from f in RoutingFeedbackRecord,
        where: f.decision_id in ^decision_ids,
        order_by: [asc: f.received_at],
        select: %{
          decision_id: f.decision_id,
          virtual_key_id: f.virtual_key_id,
          outcome: f.outcome,
          label: f.label,
          comment: f.comment,
          source_kind: f.source_kind,
          received_at: f.received_at
        }

    query =
      case Keyword.get(opts, :since) do
        %DateTime{} = since -> from f in query, where: f.received_at >= ^since
        nil -> query
      end

    Repo.all(query)
  end

  @doc "The outcome vocabulary, in the order a report counts it."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc "The source vocabulary; the default is `human`."
  @spec sources() :: [String.t()]
  def sources, do: @sources

  ## Validation

  # Every field is checked, and every failure is collected. A `with` chain
  # would answer with whichever field happens to be first in the pipeline,
  # which reads to a client as the body being fixed one error at a time.
  defp validate(params) do
    checked = [
      {:decision_id, decision_id(params["decision_id"])},
      {:outcome, outcome(params["outcome"])},
      {:label, bounded(params["label"], @label_bytes, "label")},
      {:comment, bounded(params["comment"], @comment_bytes, "comment")},
      {:source_kind, source(params["source"])},
      {:idempotency_key,
       bounded(params["idempotency_key"], @idempotency_bytes, "idempotency_key")}
    ]

    errors =
      for {_field, {:error, message_map}} <- checked, reduce: %{} do
        acc -> Map.merge(acc, message_map)
      end

    if errors == %{} do
      {:ok, Map.new(checked, fn {field, {:ok, value}} -> {field, value} end)}
    else
      {:error, errors}
    end
  end

  defp decision_id(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, %{"decision_id" => "must be a UUID"}}
    end
  end

  defp decision_id(_absent), do: {:error, %{"decision_id" => "is required"}}

  defp outcome(value) when value in @outcomes, do: {:ok, value}

  defp outcome(_invalid),
    do: {:error, %{"outcome" => "must be one of #{Enum.join(@outcomes, ", ")}"}}

  defp source(nil), do: {:ok, @default_source}
  defp source(value) when value in @sources, do: {:ok, value}

  defp source(_invalid),
    do: {:error, %{"source" => "must be one of #{Enum.join(@sources, ", ")}"}}

  # Bounded rather than truncated: a comment cut at 2 KB is a different
  # comment, and a truncated idempotency key would collide with somebody
  # else's.
  defp bounded(nil, _max, _field), do: {:ok, nil}

  defp bounded(value, max, field) when is_binary(value) do
    if byte_size(value) <= max,
      do: {:ok, value},
      else: {:error, %{field => "must be at most #{max} bytes"}}
  end

  defp bounded(_invalid, _max, field), do: {:error, %{field => "must be a string"}}

  defp insert(row) do
    case Repo.insert_all(RoutingFeedbackRecord, [row],
           on_conflict: :nothing,
           conflict_target: @conflict_target
         ) do
      {1, _rows} -> {:ok, :created}
      {0, _rows} -> {:ok, :duplicate}
    end
  end
end
