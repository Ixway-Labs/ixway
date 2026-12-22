defmodule Ixway.Efficiency.Presentation do
  @moduledoc """
  Current-authority projections of persisted findings. Evidence is revalidated
  against reconstructed inputs on every read. Public projections never disclose
  content hashes, label digests, unvalidated source prose or another owner's
  occurrences. Missing evidence changes coverage, never human disposition.
  """
  import Ecto.Query

  alias Ixway.Efficiency.{
    Accounting,
    Assessment,
    Catalog,
    Comparison,
    EvidenceExcerpt,
    Finding,
    Method,
    Occurrence,
    Review,
    Run,
    Scope
  }

  alias Ixway.Query.Scope, as: QueryScope
  alias Ixway.Repo

  @doc "Builds a finding summary from occurrences still visible to this reader."
  @spec finding(scope :: QueryScope.t(), row :: Finding.t()) :: map()
  def finding(scope, row) do
    {occurrences, requests, total} = retained(scope, row)
    metrics = metrics(row.type_id, occurrences, requests)

    %{
      id: row.id,
      issue_id: row.issue_id,
      project_id: row.project_id,
      type_id: row.type_id,
      type_version: row.type_version,
      title: Method.wording(row.type_id).finding_title,
      source: row.source,
      review_state: row.review_state,
      review_revision: row.review_revision,
      verification_state: row.verification_state,
      observation_state: coverage_state(length(occurrences), total),
      first_seen_at: row.first_seen_at,
      last_seen_at: row.last_seen_at,
      metrics: metrics,
      observation_confidence: "observed",
      avoidability_confidence: "unknown"
    }
  end

  @doc "Adds retained occurrences and review context to the finding summary."
  @spec detail(scope :: QueryScope.t(), row :: Finding.t()) :: map()
  def detail(scope, row) do
    {occurrences, _requests, _total} = retained(scope, row)
    allowed_content = Scope.content?(scope)
    captured = if allowed_content, do: captured_ids(occurrences), else: MapSet.new()
    content = MapSet.size(captured) > 0
    # Call labels and reviewer notes are not the evidence's bytes: they stay
    # readable while its content window is open, captured or not, and hide
    # once it has been forgotten.
    open = allowed_content and evidence_open?(occurrences)
    context = if open, do: context(scope, row, occurrences), else: []

    definition = cited_definition(row)

    assessments =
      Repo.all(
        from a in Assessment,
          join: run in Run,
          on: run.id == a.run_id,
          where: a.finding_id == ^row.id,
          order_by: [desc: a.revision],
          limit: 20,
          select: %{
            revision: a.revision,
            source: a.source,
            method_version: run.method_version,
            config_revision: run.config_revision,
            config: run.config,
            coverage: run.coverage,
            window_start: run.window_start,
            window_end: run.window_end,
            evidence: a.evidence
          }
      )
      |> Enum.map(fn assessment ->
        provenance = assessment.evidence["provenance"] || %{}

        coverage =
          if row.project_id in scope.aggregate_projects,
            do: assessment.coverage,
            else: %{
              "scope" =>
                "Broader run coverage withheld; finding metrics cover only your retained occurrences.",
              "partial" => true
            }

        assessment
        |> Map.delete(:evidence)
        |> Map.merge(%{
          coverage: coverage,
          execution_provenance: provenance["execution_provenance"],
          first_seen_at: provenance["first_seen_at"],
          claim: definition["claim"],
          limitations: definition["legitimate_cases"] ++ definition["telemetry_gaps"]
        })
      end)

    reviews = reviews(row, open)

    comparisons =
      Repo.all(
        from c in Comparison,
          where: c.finding_id == ^row.id,
          order_by: [desc: c.inserted_at],
          limit: 20
      )
      |> Enum.filter(fn comparison ->
        case Repo.get(Finding, comparison.later_finding_id) do
          nil -> false
          later -> Scope.key_visible?(scope, later.project_id, later.virtual_key_id)
        end
      end)
      |> Enum.map(fn comparison ->
        later = Repo.get!(Finding, comparison.later_finding_id)

        before_metrics = finding(scope, row).metrics
        after_metrics = finding(scope, later).metrics

        current_metrics = %{
          "before" => before_metrics,
          "after" => after_metrics,
          "stored_bytes_per_request_before" => bytes_per_request(before_metrics),
          "stored_bytes_per_request_after" => bytes_per_request(after_metrics),
          "task_comparability" => "unknown",
          "outcome_comparability" => "unknown",
          "verified_savings_usd" => nil
        }

        comparison
        |> Map.take([:id, :state, :reason, :inserted_at])
        |> Map.put(:metrics, current_metrics)
      end)

    %{
      finding: finding(scope, row),
      occurrences:
        occurrences |> with_calls(allowed_content) |> Enum.map(&public_occurrence(&1, captured)),
      owned_by_caller: owned_by_caller?(scope, row),
      assessments: assessments,
      reviews: reviews,
      comparisons: comparisons,
      can_review: Scope.reviewer?(scope.caller, row.project_id, row.virtual_key_id),
      content_visible: content,
      content_state: content_state(allowed_content, content),
      content_restriction: content_restriction(scope),
      tools: context |> Enum.map(& &1.tool_name) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
      labels: Enum.reject(context, &is_nil(&1.summary)),
      comparison_options: comparison_options(scope, row)
    }
  end

  # Whether the finding is the viewer's own custody: the request and session
  # pages admit a reader who is not org-wide only for their own rows.
  defp owned_by_caller?(%{caller: %{actor_id: actor_id}}, row) when is_binary(actor_id) do
    Repo.exists?(
      from k in "virtual_keys",
        where: k.id == type(^row.virtual_key_id, :binary_id),
        where: k.custody_kind == "personal",
        where: k.owner_user_id == type(^actor_id, :binary_id)
    )
  end

  defp owned_by_caller?(_scope, _row), do: false

  # The tool call each occurrence's block answers, joined on the block hash
  # within the request's own session and agent: its tool name, the call to
  # open in the session timeline, and whether it failed. A block shared by
  # several calls takes the earliest. Tool definitions have no call; their
  # name is the block's own (`tool_name`, already on the occurrence).
  defp with_calls([], _content), do: []

  defp with_calls(occurrences, content) do
    sessions = occurrences |> Enum.map(& &1.session_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    hashes = occurrences |> Enum.map(& &1.block_hash) |> Enum.uniq()

    calls =
      from(t in "tool_calls",
        where: t.session_id in type(^sessions, {:array, :binary_id}),
        where: t.result_block_hash in ^hashes,
        distinct: [t.session_id, t.agent_id, t.result_block_hash],
        order_by: [asc: t.session_id, asc: t.agent_id, asc: t.result_block_hash, asc: t.id],
        select: {
          {type(t.session_id, :binary_id), type(t.agent_id, :binary_id), t.result_block_hash},
          %{
            id: type(t.id, :binary_id),
            tool_name: fragment("left(?, 256)", t.tool_name),
            is_error: t.is_error
          }
        }
      )
      |> Repo.all()
      |> Map.new()

    Enum.map(occurrences, fn o ->
      call = Map.get(calls, {o.session_id, o.agent_id, o.block_hash})

      Map.merge(o, %{
        tool_call_id: call && call.id,
        tool_name: if(content, do: (call && call.tool_name) || o.tool_name),
        failed: call && call.is_error
      })
    end)
  end

  # The definition the finding was established under; a version no shipped
  # release carries falls back to the current one.
  defp cited_definition(row),
    do: Catalog.definition(row.type_id, row.type_version) || Catalog.definition(row.type_id)

  @doc "Retained occurrences and their unique current request accounting basis."
  @spec retained(scope :: QueryScope.t(), row :: Finding.t()) ::
          {[map()], [map()], non_neg_integer()}
  def retained(scope, row) do
    base = Scope.requests(scope, row.project_id)

    occurrences =
      Repo.all(
        from o in Occurrence,
          join: r in subquery(base),
          on: r.id == o.request_id,
          join: b in "request_input_blocks",
          on:
            b.gateway_request_id == r.id and b.position == o.position and
              b.block_hash == o.block_hash,
          join: c in "content_blocks",
          on: c.hash == b.block_hash,
          where: o.finding_id == ^row.id and r.virtual_key_id == ^row.virtual_key_id,
          order_by: [asc: o.requested_at, asc: o.request_id, asc: o.position],
          limit: 20_000,
          select: %{
            id: o.id,
            request_id: o.request_id,
            position: o.position,
            block_hash: o.block_hash,
            requested_at: r.requested_at,
            session_id: r.derived_session_id,
            agent_id: r.derived_agent_id,
            tool_name: fragment("left(?, 256)", c.tool_name),
            stored_bytes: c.byte_len,
            local_tokens: c.token_len,
            tokenizer: c.tokenizer,
            content_forgotten_at: c.content_forgotten_at,
            content_omitted: c.content_omitted,
            content_present: not is_nil(c.content)
          }
      )

    requests = Accounting.requests(scope, row.project_id, occurrences)
    total = Repo.one(from o in Occurrence, where: o.finding_id == ^row.id, select: count(o.id))
    {occurrences, requests, total}
  end

  @doc "Current measurements of a type's retained occurrences."
  @spec metrics(type_id :: String.t(), occurrences :: [map()], requests :: [map()]) :: map()
  def metrics(type_id, occurrences, requests),
    do: Method.fetch!(type_id).metrics(occurrences, requests)

  @doc "Checks occurrence membership and content access before returning evidence."
  @spec evidence(scope :: QueryScope.t(), row :: Finding.t(), occurrence_id :: String.t()) ::
          {:ok, map()} | {:error, atom()}
  def evidence(scope, row, occurrence_id) do
    {occurrences, _, _} = retained(scope, row)

    with true <- Scope.content?(scope),
         occurrence when not is_nil(occurrence) <-
           Enum.find(occurrences, &(&1.id == occurrence_id)),
         true <- content_retained?([occurrence]),
         result when is_map(result) <- EvidenceExcerpt.read(occurrence.block_hash),
         true <- content_retained?([occurrence]) do
      {:ok,
       Map.merge(result, %{
         status: "retained result excerpt",
         requested_at: occurrence.requested_at,
         stored_bytes: occurrence.stored_bytes,
         position: occurrence.position
       })}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Checks whether any occurrence still has a retained capture."
  @spec content_retained?(occurrences :: [map()]) :: boolean()
  def content_retained?(occurrences), do: MapSet.size(captured_ids(occurrences)) > 0

  # A finding's review history, its notes shown only while `open`.
  defp reviews(row, open) do
    Repo.all(
      from r in Review, where: r.finding_id == ^row.id, order_by: [desc: r.revision], limit: 50
    )
    |> Enum.map(fn review ->
      %{
        revision: review.revision,
        status: review.status,
        inserted_at: review.inserted_at,
        rationale: if(open, do: review.rationale),
        remediation_ref: if(open, do: review.remediation_ref)
      }
    end)
  end

  # Whether any occurrence's content window is still open: its content has
  # not been forgotten, stored or not. A block never
  # captured is never forgotten, so this holds with capture off.
  defp evidence_open?(occurrences),
    do: Enum.any?(occurrences, &is_nil(&1.content_forgotten_at))

  defp captured_ids(occurrences) do
    ids =
      for o <- occurrences,
          is_nil(o.content_forgotten_at) and not o.content_omitted and
            Map.get(o, :content_present, true),
          do: o.request_id

    Repo.all(
      from c in "raw_captures",
        where: c.gateway_request_id in type(^ids, {:array, :binary_id}),
        distinct: c.gateway_request_id,
        select: type(c.gateway_request_id, :binary_id)
    )
    |> MapSet.new()
  end

  defp bytes_per_request(%{"distinct_requests" => count, "stored_byte_occurrences" => bytes})
       when count > 0, do: bytes / count

  defp bytes_per_request(_), do: nil

  defp content_restriction(scope) do
    fresh = QueryScope.refresh(scope)
    policy = fresh.read_policy

    cond do
      not fresh.content -> "content_permission"
      not policy["query.prose_visible"] -> "prose_disabled"
      not policy["insights.individual_narratives"] -> "individual_narratives_disabled"
      true -> nil
    end
  end

  defp content_state(false, _), do: "restricted"
  defp content_state(true, false), do: "unavailable"
  defp content_state(true, true), do: "available"

  defp comparison_options(scope, row) do
    cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

    Repo.all(
      from f in Finding,
        where:
          f.project_id == ^row.project_id and f.virtual_key_id == ^row.virtual_key_id and
            f.type_id == ^row.type_id and f.first_seen_at > ^row.last_seen_at and
            f.last_seen_at >= ^cutoff,
        order_by: [desc: f.first_seen_at, desc: f.id],
        limit: 20
    )
    |> Enum.map(&finding(scope, &1))
    |> Enum.filter(&(&1.metrics["distinct_requests"] > 0))
    |> Enum.map(&Map.take(&1, [:id, :title, :first_seen_at, :last_seen_at, :metrics]))
  end

  defp context(_scope, _row, []), do: []

  defp context(scope, row, occurrences) do
    # Resolve only labels still attached to a paired call in a visible current
    # carrier. No memoized label can confer access by its digest.
    ids = Enum.map(occurrences, & &1.request_id)
    hashes = Enum.map(occurrences, & &1.block_hash)
    base = Scope.requests(scope, row.project_id)

    Repo.all(
      from r in subquery(base),
        join: t in "tool_calls",
        on: t.session_id == r.derived_session_id and t.agent_id == r.derived_agent_id,
        join: ub in "request_input_blocks",
        on: ub.gateway_request_id == r.id and ub.block_hash == t.use_block_hash,
        join: rb in "request_input_blocks",
        on: rb.gateway_request_id == r.id and rb.block_hash == t.result_block_hash,
        join: uc in "content_blocks",
        on: uc.hash == ub.block_hash,
        join: rc in "content_blocks",
        on: rc.hash == rb.block_hash,
        left_join: l in "labeled_calls",
        on: l.tool_call_id == t.id,
        left_join: i in "call_insights",
        on: i.id == l.call_insight_id,
        where: r.id in ^ids and r.virtual_key_id == ^row.virtual_key_id,
        where: is_nil(uc.content_forgotten_at) and is_nil(rc.content_forgotten_at),
        where: t.result_block_hash in ^hashes,
        distinct: true,
        limit: 10,
        select: %{
          tool_name: fragment("left(?, 256)", t.tool_name),
          summary: i.summary,
          taxonomy_version: i.taxonomy_version,
          model_id: i.model_id
        }
    )
  end

  defp public_occurrence(o, captured),
    do:
      o
      |> Map.take([
        :id,
        :request_id,
        :position,
        :requested_at,
        :stored_bytes,
        :local_tokens,
        :tokenizer,
        :session_id,
        :tool_call_id,
        :tool_name,
        :failed
      ])
      |> Map.put(:status, "retained input reference")
      |> Map.put(
        :content_available,
        MapSet.member?(captured, o.request_id) and o.content_present and
          not o.content_omitted and is_nil(o.content_forgotten_at)
      )

  defp coverage_state(0, _), do: "expired"
  defp coverage_state(count, total) when count < total, do: "partial"
  defp coverage_state(_, _), do: "active"
end
