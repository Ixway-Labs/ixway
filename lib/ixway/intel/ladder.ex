defmodule Ixway.Intel.Ladder do
  @moduledoc """
  The tiered classification ladder, as an extract
  backend: static → sampled → small local model → frontier escalation.

  The first two rungs already exist and stay where they are —
  `Ixway.Observe.Extract.Detectors` is the static rung (deterministic
  work-product detection whose output gates every LLM claim) and
  `CallSelection` is the sampled rung (errored / operator-listed /
  top-N-by-tokens). This module adds the two remaining rungs behind the
  existing `Backend` behaviour, so the extract worker and labeler are
  untouched: configure `IXWAY_EXTRACT_BACKEND=ladder` and labeling calls
  arrive here instead of going straight to an LLM.

  **The local rung is a label transfer, not a generator** — ADR-0030's
  "deterministic first; the LLM confirms and names, it does not discover"
  posture, one rung up: the digest is redacted and embedded (the fingerprint
  pipeline's own prefix), the nearest already-labeled fingerprint in the
  *same generation* is found by cosine, and if it clears the configured
  threshold that label is returned with `model_id` naming the transfer
  (`knn(model@revision)`). Below threshold — or with nothing labeled yet —
  the digest escalates to `Ixway.Observe.Extract.escalation_backend/0`,
  whose `self` flavor settles through the ledger under a
  `role: classification` key. Call and session tiers always escalate:
  fingerprints are turn-grain.

  What bounds the candidate scan: `@candidate_limit` most-recent labeled
  fingerprints, loaded as one tensor. At the extract queue's single slot
  that is one bounded matrix product per label call; an ANN index is a
  measured later decision, not a v1 default.
  """

  @behaviour Ixway.Observe.Extract.Backend

  import Ecto.Query

  alias Ixway.Intel
  alias Ixway.Intel.{FingerprintedTurn, TurnFingerprint}
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{Backend, LabeledTurn, TurnInsight}
  alias Ixway.Operator.Settings
  alias Ixway.Repo
  alias Ixway.Security.Redact

  @candidate_limit 2000
  @default_threshold 0.85

  @impl true
  def id, do: "ladder"

  @impl true
  def label_turn(digest, authorize \\ fn -> :ok end) do
    case local_rung(digest, authorize) do
      {:ok, label} ->
        rung_telemetry(:local, :turn)
        {:ok, label}

      :escalate ->
        rung_telemetry(:escalated, :turn)
        escalate(digest, :label_turn, authorize)

      {:error, :authority_revoked} = refused ->
        refused
    end
  end

  @impl true
  def label_call(digest, authorize \\ fn -> :ok end) do
    rung_telemetry(:escalated, :call)
    escalate(digest, :label_call, authorize)
  end

  @impl true
  def label_session(digest, authorize \\ fn -> :ok end) do
    rung_telemetry(:escalated, :session)
    escalate(digest, :label_session, authorize)
  end

  @doc "The cosine confidence the local rung must clear before answering."
  @spec threshold() :: float()
  def threshold do
    case Settings.resolve("intel.ladder_threshold") do
      {:ok, %{source: source, value: value}} when source in [:environment, :store] -> value
      _default -> Keyword.get(Intel.config(), :ladder_threshold, @default_threshold)
    end
  end

  defp local_rung(digest, authorize) do
    with embedder when embedder != :off <- Intel.embedder(),
         scrubbed = Redact.scrub(digest),
         :ok <- authorize.(),
         {:ok, [query]} <- embedder.embed([scrubbed]),
         candidates = labeled_candidates(Intel.generation()),
         {:ok, best, similarity} <- nearest(query, candidates),
         true <- similarity >= threshold() do
      {:ok, transfer(best, similarity)}
    else
      {:error, :authority_revoked} = refused -> refused
      _below_or_unavailable -> :escalate
    end
  end

  defp escalate(digest, fun, authorize) do
    case Extract.escalation_backend() do
      :off -> {:error, :escalation_unconfigured}
      {:ok, backend} -> Backend.call(backend, fun, digest, authorize)
    end
  end

  defp labeled_candidates(generation) do
    # DISTINCT on the fingerprint, not the anchor. The joins fan out — one
    # row per labeled turn carrying this content — so on a corpus where the
    # same prompt recurs a hundred times, a hundred identical embeddings
    # would eat the candidate window and the rung would compare against a
    # handful of distinct prompts while believing it had thousands.
    distinct =
      from f in TurnFingerprint,
        join: a in FingerprintedTurn,
        on: a.turn_fingerprint_id == f.id,
        join: lt in LabeledTurn,
        on: lt.turn_id == a.turn_id,
        join: ti in TurnInsight,
        on: ti.id == lt.turn_insight_id,
        where: f.model_id == ^generation.model_id,
        where: f.model_revision == ^generation.model_revision,
        where: f.pipeline_version == ^generation.pipeline_version,
        distinct: f.id,
        select: %{
          embedding: f.embedding,
          dims: f.dims,
          inserted_at: f.inserted_at,
          summary: ti.summary,
          activity: ti.activity,
          domain: ti.domain,
          keywords: ti.keywords
        }

    Repo.all(
      from c in subquery(distinct),
        order_by: [desc: c.inserted_at],
        limit: @candidate_limit
    )
  end

  defp nearest(_query, []), do: :none

  defp nearest(query, candidates) do
    matrix =
      candidates
      |> Enum.map(fn %{embedding: binary, dims: dims} ->
        binary |> Nx.from_binary(:f32) |> Nx.reshape({dims})
      end)
      |> Nx.stack()

    # Embeddings are stored L2-normalized (the pipeline's `:l2_norm` /
    # normalized stub), so cosine similarity is one matrix-vector product.
    similarities = Nx.dot(matrix, Nx.as_type(query, :f32))
    index = similarities |> Nx.argmax() |> Nx.to_number()

    {:ok, Enum.at(candidates, index), Nx.to_number(similarities[index])}
  end

  defp transfer(candidate, similarity) do
    generation = Intel.generation()

    %{
      label: %{
        "summary" => candidate.summary,
        "activity" => candidate.activity,
        "domain" => candidate.domain,
        "keywords" => candidate.keywords
      },
      model_id:
        "knn(#{generation.model_id}@#{String.slice(generation.model_revision, 0, 12)}," <>
          "sim=#{Float.round(similarity, 4)})"
    }
  end

  defp rung_telemetry(rung, tier) do
    :telemetry.execute([:ixway, :intel, :ladder], %{count: 1}, %{rung: rung, tier: tier})
  end
end
