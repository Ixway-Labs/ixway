defmodule Ixway.Observe.Extract.Labeler do
  @moduledoc """
  The labeling contract: digest in, normalized persisted row out (ADR-0030).

  One backend call per turn, then two layers of discipline. The changesets
  normalize the label itself — categories degrade to `"unknown"`, keyword
  violations are dropped, never the row. Reconciliation applies the evidence
  rule to work products: detector candidates are authoritative for existence,
  so a candidate the model titled persists as `confirmed`, a candidate it
  ignored persists as `deterministic`, a soft kind it alone can see persists
  as `llm` — and a hard kind it invented without a candidate is refused.

  Persistence is memo-shaped: the row upserts on `digest_hash`, so relabeling
  a digest (new model, new taxonomy version) replaces the label in place and
  swaps its work products — same row identity, never a duplicate. Deciding
  *whether* to label (the memo skip, pacing, backoff) is the worker's job,
  not this module's.

  Once a turn's products are written they are pointed at the turn's durable
  outputs (`Ixway.Observe.Outputs.Link`, ADR-0067): the labeler titles an
  output and nominates a turn's `document` among its written files, and
  never mints a locator.
  """

  import Ecto.Query

  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    Backend,
    CallInsight,
    Decisions,
    Digest,
    LabeledTurn,
    SessionDigest,
    SessionInsight,
    Taxonomy,
    TurnInsight,
    WorkContext,
    WorkProduct
  }

  alias Ixway.Observe.Outputs.Link
  alias Ixway.Repo

  @replace_on_relabel [
    :source_digest_hash,
    :decision,
    :summary,
    :activity,
    :domain,
    :work_context,
    :topics,
    :keywords,
    :model_id,
    :backend_id,
    :taxonomy_version,
    :updated_at
  ]

  @call_replace_on_relabel [
    :summary,
    :model_id,
    :backend_id,
    :taxonomy_version,
    :updated_at
  ]

  @typedoc """
  A detector hit awaiting confirmation: the kind is authoritative, the refs
  are the evidence (commit sha, file paths, …), and `tool_call_id` anchors it
  to the call that produced it when there is one.
  """
  @type candidate :: %{
          required(:kind) => String.t(),
          optional(:title) => String.t() | nil,
          optional(:tool_use_id) => String.t() | nil,
          optional(:tool_call_id) => Ecto.UUID.t() | nil,
          optional(:refs) => map()
        }

  @typedoc "Current authority callback carried into backend dispatch."
  @type authorizer :: (-> :ok | {:error, term()})

  @typedoc "One turn to label: its digest, boundary-message id, and detector candidates."
  @type turn :: %{
          required(:digest) => String.t(),
          optional(:turn_id) => Ecto.UUID.t() | nil,
          optional(:candidates) => [candidate()],
          optional(:decision_plan) => map() | nil,
          optional(:authorize) => authorizer()
        }

  @doc """
  Labels one turn through the given backend and persists the normalized
  insight row plus its reconciled work products, atomically.
  """
  @spec label_turn(backend :: module(), turn :: turn()) ::
          {:ok, TurnInsight.t()} | {:error, term()}
  def label_turn(backend, %{digest: digest} = turn) do
    plan =
      Map.get_lazy(turn, :decision_plan, fn -> Decisions.plan("turn", turn[:turn_id], digest) end)

    with {:ok, %{label: generated, model_id: model_id} = generation} <-
           Backend.call(backend, :label_turn, digest, authorizer(turn)),
         {:ok, raw, decision} <- Decisions.classify(generated, digest, plan, authorizer(turn)) do
      attrs = %{
        digest_hash: Decisions.memo_hash(digest, plan),
        source_digest_hash: if(plan, do: Digest.hash(digest)),
        decision: provenance(decision, generation, backend),
        summary: Map.get(raw, "summary"),
        activity: Map.get(raw, "activity"),
        domain: Map.get(raw, "domain"),
        # A turn's own guess at a project is what it was about: a topic.
        work_context: WorkContext.resolve(digest, nil),
        topics: Map.get(raw, "topics"),
        keywords: Map.get(raw, "keywords"),
        model_id: model_id,
        backend_id: backend.id()
      }

      raw
      |> Map.get("work_products")
      |> List.wrap()
      |> reconcile_work_products(Map.get(turn, :candidates, []))
      |> persist(attrs, Map.get(turn, :turn_id))
      |> link_outputs(Map.get(turn, :turn_id))
    end
  end

  defp link_outputs({:ok, insight}, turn_id) when is_binary(turn_id) do
    Link.link_turn(turn_id)
    {:ok, insight}
  end

  defp link_outputs(result, _turn_id), do: result

  @typedoc "One call to label: its digest and optional authority check; the label names no call."
  @type call :: %{
          required(:digest) => String.t(),
          optional(:authorize) => authorizer()
        }

  @doc """
  Labels one call through the given backend and persists the normalized
  insight row (the sampled tier) — the turn contract, minus the parts
  a one-line intent label has no use for: no categories, no keywords, no
  work products, so no reconciliation and no transaction. The upsert is the
  same memo shape: relabeling a digest replaces the label in place.

  It persists no anchor. Which calls this label describes is `LabeledCall`'s
  answer, written by the worker along the one path a memo hit also takes
  (ADR-0037).
  """
  @spec label_call(backend :: module(), call :: call()) ::
          {:ok, CallInsight.t()} | {:error, term()}
  def label_call(backend, %{digest: digest} = call) do
    with {:ok, %{label: raw, model_id: model_id}} <-
           Backend.call(backend, :label_call, digest, authorizer(call)) do
      %CallInsight{}
      |> CallInsight.changeset(%{
        digest_hash: Digest.hash(digest),
        summary: Map.get(raw, "summary"),
        model_id: model_id,
        backend_id: backend.id()
      })
      |> Repo.insert(
        on_conflict: {:replace, @call_replace_on_relabel},
        conflict_target: :digest_hash,
        returning: true
      )
    end
  end

  @doc """
  Reconciles the model's proposed work products against the detector
  candidates. Each candidate confirms at most one proposal of its kind;
  proposals of hard kinds with no candidate left, and off-list kinds, are
  dropped — never the row. Unconsumed candidates come back `deterministic`:
  detectors are authoritative for existence whether or not the model noticed.
  """
  @spec reconcile_work_products(proposed :: [map()], candidates :: [candidate()]) :: [map()]
  def reconcile_work_products(proposed, candidates) do
    {rows, unconsumed} =
      Enum.reduce(proposed, {[], candidates}, fn raw, {rows, remaining} ->
        case reconcile_one(raw, remaining) do
          {:ok, row, remaining} -> {[row | rows], remaining}
          :drop -> {rows, remaining}
        end
      end)

    Enum.reverse(rows, Enum.map(unconsumed, &deterministic_row/1))
  end

  defp reconcile_one(raw, remaining) when is_map(raw) do
    kind = normalize_kind(Map.get(raw, "kind"))

    case {kind, kind && pop_candidate(remaining, kind)} do
      {nil, _pop} ->
        :drop

      {kind, {candidate, remaining}} ->
        row = %{
          kind: kind,
          title: string_or_nil(Map.get(raw, "title")) || Map.get(candidate, :title),
          detail: string_or_nil(Map.get(raw, "detail")),
          source: "confirmed",
          tool_call_id: Map.get(candidate, :tool_call_id),
          refs: Map.get(candidate, :refs, %{})
        }

        {:ok, row, remaining}

      {kind, nil} ->
        if Taxonomy.hard_kind?(kind) do
          :drop
        else
          row = %{
            kind: kind,
            title: string_or_nil(Map.get(raw, "title")),
            detail: string_or_nil(Map.get(raw, "detail")),
            source: "llm",
            tool_call_id: nil,
            refs: nominated_path(kind, raw)
          }

          {:ok, row, remaining}
        end
    end
  end

  defp reconcile_one(_raw, _remaining), do: :drop

  # The one thing the model may say about a document's whereabouts: which
  # written file it is. Kept as a ref so `Link` can match it against the
  # turn's file outputs — a nomination, never a locator of its own.
  defp nominated_path("document", raw) do
    case string_or_nil(Map.get(raw, "path")) do
      nil -> %{}
      path -> %{"path" => path}
    end
  end

  defp nominated_path(_kind, _raw), do: %{}

  defp deterministic_row(candidate) do
    %{
      kind: candidate.kind,
      title: Map.get(candidate, :title),
      detail: nil,
      source: "deterministic",
      tool_call_id: Map.get(candidate, :tool_call_id),
      refs: Map.get(candidate, :refs, %{})
    }
  end

  defp normalize_kind(raw) when is_binary(raw) do
    kind = raw |> String.trim() |> String.downcase()
    if kind in Taxonomy.kind_names(), do: kind
  end

  defp normalize_kind(_raw), do: nil

  @typedoc "One session to label: its digest and the facts the row must record."
  @type session :: %{
          required(:digest) => String.t(),
          required(:counts) => map(),
          optional(:session_id) => Ecto.UUID.t() | nil,
          optional(:decision_plan) => map() | nil,
          optional(:decision_state) => String.t(),
          optional(:authorize) => authorizer()
        }

  @doc """
  Labels one session through the given backend and upserts the row on its
  memo key (ADR-0034).

  `counts` carries what the caller measured — turns seen and total, whether
  the path was truncated, and how many work products a *detector* proved.
  That last one is not decoration: it is what the changeset gates `delivered`
  against, so the model's verdict cannot outrun the evidence.
  """
  @spec label_session(backend :: module(), session :: session()) ::
          {:ok, SessionInsight.t()} | {:error, term()}
  def label_session(backend, %{digest: digest, counts: counts} = session) do
    plan =
      Map.get_lazy(session, :decision_plan, fn ->
        Decisions.plan("session", session[:session_id], digest)
      end)

    with {:ok, %{label: generated, model_id: model_id} = generation} <-
           Backend.call(backend, :label_session, digest, authorizer(session)),
         {:ok, raw, decision} <-
           Decisions.classify(
             generated,
             Map.get(session, :decision_state, digest),
             plan,
             authorizer(session)
           ) do
      attrs =
        Map.merge(counts, %{
          session_key_hash: Decisions.memo_hash(digest, plan),
          source_digest_hash: if(plan, do: SessionDigest.hash(digest)),
          decision: provenance(decision, generation, backend),
          purpose: string_or_nil(Map.get(raw, "purpose")),
          narrative: string_or_nil(Map.get(raw, "narrative")),
          primary_activity: Map.get(raw, "primary_activity"),
          primary_domain: Map.get(raw, "primary_domain"),
          archetype: Map.get(raw, "archetype"),
          outcome: Map.get(raw, "outcome"),
          work_context: WorkContext.resolve(digest, raw["work_context"]),
          topics: Map.get(raw, "topics"),
          keywords: Map.get(raw, "keywords"),
          model_id: model_id,
          backend_id: backend.id(),
          digest_version: SessionDigest.version()
        })

      upsert_session(SessionInsight.changeset(%SessionInsight{}, attrs))
    end
  end

  defp provenance(decision, _generation, _backend) when map_size(decision) == 0, do: %{}

  defp provenance(decision, generation, backend) do
    Map.put(decision, "generator", %{
      "model" => generation.model_id,
      "backend" => backend.id(),
      "ledger_request_id" => generation[:request_id]
    })
  end

  defp authorizer(input), do: Map.get(input, :authorize, fn -> :ok end)

  # Re-labeling the same key replaces the label in place, exactly as a turn
  # re-label does; the anchor stays with whichever sessions hold the content.
  @session_replace_on_relabel [
    :source_digest_hash,
    :decision,
    :purpose,
    :narrative,
    :primary_activity,
    :primary_domain,
    :archetype,
    :outcome,
    :work_context,
    :topics,
    :keywords,
    :turns_seen,
    :turns_total,
    :turns_labeled,
    :truncated,
    :hard_products,
    :model_id,
    :backend_id,
    :taxonomy_version,
    :session_taxonomy_version,
    :digest_version,
    :updated_at
  ]

  defp upsert_session(changeset) do
    Repo.insert(changeset,
      on_conflict: {:replace, @session_replace_on_relabel},
      conflict_target: :session_key_hash,
      returning: true
    )
  end

  defp pop_candidate(candidates, kind) do
    case Enum.split_while(candidates, &(&1.kind != kind)) do
      {_skipped, []} -> nil
      {skipped, [match | rest]} -> {match, skipped ++ rest}
    end
  end

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

  # One transaction: upsert the insight on its memo key, drop the previous
  # label's products, write the reconciled set. Any failed step rolls the
  # whole label back — a turn is labeled entirely or not at all.
  defp persist(products, attrs, turn_id) do
    changeset = TurnInsight.changeset(%TurnInsight{}, attrs)

    Repo.transaction(fn ->
      insight = upsert_insight(changeset)
      described = described_turn_ids(insight)

      Repo.delete_all(from wp in WorkProduct, where: wp.turn_insight_id == ^insight.id)
      Enum.each(products, &insert_product(&1, insight, turn_id))

      {insight, described}
    end)
    |> case do
      {:ok, {insight, described}} ->
        # A fresh label describes no turn yet, so this is empty and the
        # worker's anchor schedules the labeling turn's session. A label
        # re-written in place changed what every turn it already described
        # reads as, and the products it moved off them, in every session.
        Extract.schedule_sessions_for_turns(described)
        {:ok, insight}

      error ->
        error
    end
  end

  # The turns whose session digest renders this label: those anchored to it
  # and those holding one of its products.
  defp described_turn_ids(%TurnInsight{id: id}) do
    Repo.all(from lt in LabeledTurn, where: lt.turn_insight_id == ^id, select: lt.turn_id) ++
      Repo.all(
        from wp in WorkProduct,
          where: wp.turn_insight_id == ^id and not is_nil(wp.turn_id),
          distinct: true,
          select: wp.turn_id
      )
  end

  defp upsert_insight(changeset) do
    changeset
    |> Repo.insert(
      on_conflict: {:replace, @replace_on_relabel},
      conflict_target: :digest_hash,
      returning: true
    )
    |> case do
      {:ok, insight} -> insight
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # The product's `turn_id` names the turn the detector saw it in. Since
  # ADR-0033 the insight no longer carries one — the label describes content,
  # which may recur across turns — so it comes from the turn being labeled.
  defp insert_product(attrs, insight, turn_id) do
    changeset =
      WorkProduct.changeset(
        %WorkProduct{},
        Map.merge(attrs, %{turn_insight_id: insight.id, turn_id: turn_id})
      )

    case Repo.insert(changeset) do
      {:ok, _product} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end
end
