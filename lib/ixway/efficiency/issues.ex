defmodule Ixway.Efficiency.Issues do
  @moduledoc """
  Consolidated recommendations over independently preserved evidence examples.

  The grouping is host-owned: one recommendation per project and credential
  audience (shared credentials or one person's personal credentials). Audience
  is evidence custody, not remediation ownership. Organization and harness
  targets require additional evidence and authority contracts (ADR-0203).

  Parent reviews never overwrite example decisions. They snapshot the exact
  reviewed evidence; later observations preserve the decision and disclose a
  changed evidence basis. Reads, impact and review prose use current authority.
  """
  import Ecto.Query
  alias Ixway.{Commands, Efficiency, Repo}
  alias Ixway.Efficiency.{Finding, Issue, IssueImpact, IssueReview, Method, Scope}
  alias Ixway.Security.Redact

  @impact_concurrency 4

  @doc false
  @spec attach!(Finding.t()) :: Finding.t()
  def attach!(finding) do
    key =
      Repo.one!(
        from k in "virtual_keys",
          where: k.id == type(^finding.virtual_key_id, :binary_id),
          select: %{kind: k.custody_kind, owner: type(k.owner_user_id, :binary_id)}
      )

    kind = if key.kind == "personal", do: "individual", else: "project"
    subject = if kind == "individual", do: key.owner, else: finding.project_id

    attrs = %{
      project_id: finding.project_id,
      type_id: finding.type_id,
      recommendation_key: Method.wording(finding.type_id).recommendation_key,
      scope_kind: kind,
      scope_subject_id: subject
    }

    Repo.insert!(struct(Issue, attrs),
      on_conflict: :nothing,
      conflict_target: [
        :project_id,
        :type_id,
        :recommendation_key,
        :scope_kind,
        :scope_subject_id
      ]
    )

    issue = Repo.get_by!(Issue, attrs)

    if finding.issue_id == issue.id,
      do: finding,
      else: finding |> Ecto.Changeset.change(issue_id: issue.id) |> Repo.update!()
  end

  @doc "Lists consolidated recommendations without their individual examples."
  @spec list(term(), keyword()) :: {:ok, [map()]} | {:error, atom()}
  def list(caller, opts \\ []) do
    with {:ok, listed} <- list_with_examples(caller, opts) do
      {:ok, Enum.map(listed, fn {issue, _examples} -> issue end)}
    end
  end

  @doc """
  `list/2` with each recommendation's examples, as `get/2` would show them,
  from the same impact read rather than a second one per recommendation.
  """
  @spec list_with_examples(term(), keyword()) :: {:ok, [{map(), [map()]}]} | {:error, atom()}
  def list_with_examples(caller, opts \\ []) do
    scope = Scope.for_caller(caller, opts[:project_id])
    limit = Keyword.get(opts, :limit, 25)

    if is_integer(limit) and limit in 1..50 do
      listed = scope |> selected(opts, limit) |> expand(scope, opts[:bounds])

      Efficiency.deliver(scope, {:ok, listed})
    else
      {:error, :invalid_limit}
    end
  end

  @doc """
  The recommendation table and the overview's per-type selection, sharing one
  impact reconstruction for recommendations appearing in both populations.
  The table keeps its global limit; each overview type keeps its own limit.
  """
  @spec list_with_overview(caller :: term(), opts :: keyword(), per_type :: pos_integer()) ::
          {:ok, %{issues: [map()], overview: [{map(), [map()]}]}} | {:error, atom()}
  def list_with_overview(caller, opts, per_type) when per_type in 1..50 do
    scope = Scope.for_caller(caller, opts[:project_id])
    limit = Keyword.get(opts, :limit, 25)

    if is_integer(limit) and limit in 1..50 do
      table = selected(scope, opts, limit)

      types = List.wrap(opts[:type_id] || Method.type_ids())

      overview =
        Enum.flat_map(types, fn type_id ->
          selected(scope, Keyword.put(opts, :type_id, type_id), per_type)
        end)

      expanded =
        (table ++ overview)
        |> Enum.uniq_by(& &1.id)
        |> expand(scope, opts[:bounds])
        |> Map.new(fn {issue, _examples} = pair -> {issue.id, pair} end)

      result = %{
        issues: for(row <- table, {issue, _} <- List.wrap(expanded[row.id]), do: issue),
        overview: for(row <- overview, pair <- List.wrap(expanded[row.id]), do: pair)
      }

      Efficiency.deliver(scope, {:ok, result})
    else
      {:error, :invalid_limit}
    end
  end

  defp selected(scope, opts, limit) do
    scope
    |> eligible(opts[:bounds])
    |> own_only(opts[:own_only], scope)
    |> filtered(opts)
    |> recent(limit)
    |> Repo.all()
  end

  defp filtered(query, opts) do
    query
    |> status_filter(opts[:status])
    |> type_filter(opts[:type_id])
    |> principal_filter(opts[:principal_id])
  end

  @doc """
  True counts of the findings and recommendations the caller may list, by type,
  under the same filters as `list/2`. Unlike the expanded examples, nothing here
  is capped at a display limit; it counts the retained 30-day findings that
  belong to a listable recommendation.
  """
  @spec type_counts(term(), keyword()) ::
          {:ok,
           %{String.t() => %{findings: non_neg_integer(), recommendations: non_neg_integer()}}}
          | {:error, atom()}
  def type_counts(caller, opts \\ []) do
    scope = Scope.for_caller(caller, opts[:project_id])
    cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

    listable =
      scope
      |> eligible(opts[:bounds])
      |> own_only(opts[:own_only], scope)
      |> filtered(opts)
      |> select([i], %{
        id: i.id,
        kind: i.scope_kind,
        subject: i.scope_subject_id,
        project_id: i.project_id,
        type_id: i.type_id
      })

    counts =
      from(f in Finding,
        join: i in subquery(listable),
        on: i.id == f.issue_id and i.project_id == f.project_id and i.type_id == f.type_id,
        join: k in subquery(Scope.visible_keys(scope, scope.projects)),
        on: k.id == f.virtual_key_id and k.project_id == f.project_id,
        where: f.last_seen_at >= ^cutoff,
        where:
          (i.kind == "individual" and k.custody_kind == "personal" and
             k.owner_user_id == type(i.subject, :binary_id)) or
            (i.kind == "project" and k.custody_kind in ["service", "system"]),
        group_by: f.type_id,
        select: {f.type_id, count(f.id), count(f.issue_id, :distinct)}
      )
      |> IssueImpact.within(:last_seen_at, opts[:bounds])
      |> Repo.all()
      |> Map.new(fn {type_id, findings, recs} ->
        {type_id, %{findings: findings, recommendations: recs}}
      end)

    Efficiency.deliver(scope, {:ok, counts})
  end

  @doc """
  The people whose individual recommendations the caller may list, as
  `{principal_id, name}`, for a person filter. Empty for a reader who cannot see
  anyone else's: an own-only reader has no one to choose.
  """
  @spec people(term(), keyword()) :: [{String.t(), String.t()}]
  def people(caller, opts \\ []) do
    scope = Scope.for_caller(caller, opts[:project_id])

    if Enum.any?(scope.projects, &Scope.people?(scope, &1)) do
      scope
      |> eligible()
      |> where([i], i.scope_kind == "individual")
      |> join(:inner, [i], p in Ixway.Org.Principal,
        on: p.user_id == type(i.scope_subject_id, :binary_id)
      )
      |> select([_i, p], {p.id, p.display_name})
      |> distinct(true)
      |> Repo.all()
      |> Enum.sort_by(&String.downcase(elem(&1, 1)))
    else
      []
    end
  end

  defp expand([], _scope, _bounds), do: []

  defp expand(rows, scope, bounds) do
    ids = Enum.map(rows, & &1.id)

    reviews =
      from(r in IssueReview,
        where: r.issue_id in ^ids,
        distinct: r.issue_id,
        order_by: [asc: r.issue_id, desc: r.revision],
        select: {r.issue_id, %{evidence_revision: r.evidence_revision}}
      )
      |> Repo.all()
      |> Map.new()

    owners = owners(rows)

    rows
    |> Task.async_stream(&impact(scope, &1, bounds),
      max_concurrency: @impact_concurrency,
      timeout: :infinity
    )
    |> Enum.zip_with(rows, fn {:ok, impact}, row ->
      {Map.put(summary(row, impact, reviews[row.id]), :owner, owners[row.id]), impact.examples}
    end)
    |> Enum.reject(fn {issue, _} -> issue.metrics["distinct_requests"] == 0 end)
  end

  # One read-only impact is one authority decision. Share its account and scope
  # reloads, then leave the pass before the list's fresh delivery check. Each
  # impact is independent, so a page's few dozen run a bounded few at a time
  # rather than one after another; the bound leaves the pool to other readers.
  defp impact(scope, row, bounds) do
    Ixway.Access.pass(fn -> IssueImpact.read(scope, row, bounds) end)
  end

  @doc "Returns a recommendation with its currently visible examples and impact."
  @spec get(term(), String.t()) :: {:ok, map()} | {:error, atom()}
  def get(caller, id) do
    with {:ok, scope, row} <- fetch(caller, id),
         impact = IssueImpact.read(scope, row),
         true <- impact.metrics["distinct_requests"] > 0 do
      reviews =
        Repo.all(
          from r in IssueReview,
            where: r.issue_id == ^row.id,
            order_by: [desc: r.revision],
            limit: 10
        )

      history = Enum.map(reviews, &public_review(scope, row, &1, impact))

      detail = %{
        issue: summary(row, impact, List.first(reviews)),
        examples: impact.examples,
        reviews: history,
        can_review: reviewer?(scope, row) and not impact.coverage.partial,
        content_visible: Scope.content?(scope),
        review_evidence_revision: impact.evidence_revision,
        coverage: impact.coverage
      }

      Efficiency.deliver(scope, {:ok, detail})
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Applies an authorized disposition to the recommendation."
  @spec review(term(), String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def review(caller, id, attrs) do
    Commands.run(
      caller,
      fn current ->
        case fetch(current, id) do
          {:ok, scope, row} -> reviewer?(scope, row)
          _ -> false
        end
      end,
      fn -> record(caller, id, attrs) end,
      fn -> {:error, :forbidden} end,
      %{action: :efficiency_review, resource: id}
    )
  end

  defp record(caller, id, attrs) do
    {:ok, scope, found} = fetch(caller, id)
    Repo.query!("SET LOCAL statement_timeout = '5000ms'")
    Repo.query!("SET LOCAL lock_timeout = '1000ms'")

    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 182))", [
      "efficiency:" <> found.project_id
    ])

    row = Repo.one!(from i in Issue, where: i.id == ^id, lock: "FOR UPDATE")
    impact = IssueImpact.read(scope, row)

    with :ok <- valid_review(row, impact, attrs) do
      revision = row.review_revision + 1

      Repo.insert!(%IssueReview{
        issue_id: row.id,
        revision: revision,
        actor_id: scope.caller.actor_id,
        status: attrs.status,
        rationale: Redact.scrub(String.trim(attrs.rationale)),
        remediation_ref: redact(attrs[:remediation_ref]),
        evidence_revision: impact.evidence_revision,
        supporting_finding_ids: impact.supporting_finding_ids,
        supporting_occurrence_ids: impact.supporting_occurrence_ids
      })

      row =
        row
        |> Ecto.Changeset.change(review_state: attrs.status, review_revision: revision)
        |> Repo.update!()

      Commands.after_commit(fn ->
        Phoenix.PubSub.broadcast(
          Ixway.PubSub,
          "ixway:efficiency:" <> row.project_id,
          {:efficiency_changed, row.id}
        )
      end)

      {:ok, summary(row, impact)}
    end
  end

  defp valid_review(row, impact, attrs) do
    cond do
      row.review_revision != attrs[:expected_revision] ->
        {:error, :conflict}

      impact.coverage.partial ->
        {:error, :incomplete_evidence}

      impact.metrics["distinct_requests"] == 0 ->
        {:error, :not_found}

      impact.evidence_revision != attrs[:evidence_revision] ->
        {:error, :evidence_changed}

      attrs[:status] not in ~w(open reviewed dismissed resolved) ->
        {:error, :invalid_review}

      not text?(attrs[:rationale], 2000) ->
        {:error, :invalid_review}

      not optional_text?(attrs[:remediation_ref], 1000) ->
        {:error, :invalid_review}

      true ->
        :ok
    end
  end

  defp fetch(caller, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         scope = Scope.for_caller(caller),
         %Issue{} = row <- Repo.one(from i in eligible(scope), where: i.id == ^id) do
      {:ok, Ixway.Query.Scope.restrict(scope, [row.project_id]), row}
    else
      _ -> {:error, :not_found}
    end
  end

  defp eligible(scope, bounds \\ nil) do
    evidence = candidate_evidence(scope, bounds)

    from i in Issue,
      as: :candidate,
      where: i.project_id in ^scope.projects,
      where: exists(subquery(evidence))
  end

  # A recommendation is listed when at least one of its findings is on a key
  # the reader may see; its audience must match that key's custody.
  defp candidate_evidence(scope, bounds) do
    cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

    from(f in Finding,
      join: k in subquery(Scope.visible_keys(scope, scope.projects)),
      on: k.id == f.virtual_key_id and k.project_id == f.project_id,
      where:
        f.issue_id == parent_as(:candidate).id and
          f.project_id == parent_as(:candidate).project_id and
          f.type_id == parent_as(:candidate).type_id,
      where: f.last_seen_at >= ^cutoff,
      where:
        (parent_as(:candidate).scope_kind == "individual" and k.custody_kind == "personal" and
           k.owner_user_id == parent_as(:candidate).scope_subject_id) or
          (parent_as(:candidate).scope_kind == "project" and
             k.custody_kind in ["service", "system"]),
      select: 1
    )
    |> IssueImpact.within(:last_seen_at, bounds)
  end

  # "Personal" reads the viewer's own recommendations even when the caller
  # could read more: this only narrows what `eligible/1` already admits.
  defp own_only(query, true, %{caller: caller}) do
    actor_id = caller && caller.actor_id

    where(
      query,
      [i],
      i.scope_kind == "individual" and i.scope_subject_id in ^List.wrap(actor_id)
    )
  end

  defp own_only(query, _other, _scope), do: query

  defp recent(query, limit) do
    from i in query,
      order_by: [
        desc:
          fragment(
            "(SELECT max(f.last_seen_at) FROM efficiency_findings f JOIN virtual_keys k ON k.id = f.virtual_key_id AND NOT k.privacy_mode WHERE f.issue_id = ?)",
            i.id
          ),
        desc: i.id
      ],
      limit: ^limit
  end

  defp status_filter(query, statuses)
       when is_list(statuses) or statuses in ~w(open reviewed dismissed resolved) do
    statuses = List.wrap(statuses)
    cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

    where(
      query,
      [i],
      fragment(
        "coalesce(?, (SELECT CASE WHEN count(DISTINCT f.review_state) = 1 THEN min(f.review_state) WHEN bool_or(f.review_state = 'open') THEN 'open' ELSE 'mixed' END FROM efficiency_findings f JOIN virtual_keys k ON k.id = f.virtual_key_id AND NOT k.privacy_mode WHERE f.issue_id = ? AND f.last_seen_at >= ?))",
        i.review_state,
        i.id,
        ^cutoff
      ) in ^statuses
    )
  end

  defp status_filter(query, _), do: query

  defp type_filter(query, types) when is_binary(types) or is_list(types),
    do: where(query, [i], i.type_id in ^List.wrap(types))

  defp type_filter(query, _), do: query

  # A person is the principal linked to the key's owner; `"service"` is the
  # shared (service and system) credentials' recommendations.
  defp principal_filter(query, raw) when (is_binary(raw) and raw != "") or is_list(raw) do
    selected = List.wrap(raw)
    ids = for value <- selected, {:ok, id} <- [Ecto.UUID.cast(value)], do: id
    owners = from p in Ixway.Org.Principal, where: p.id in ^ids, select: p.user_id
    shared? = "service" in selected

    where(
      query,
      [i],
      (^shared? and i.scope_kind == "project") or
        (i.scope_kind == "individual" and i.scope_subject_id in subquery(owners))
    )
  end

  defp principal_filter(query, _), do: query

  # The owner each recommendation is held for: a person's name, or the shared
  # service key. Read only for recommendations the caller already passed
  # `eligible/1` for.
  defp owners(rows) do
    users = for %{scope_kind: "individual", scope_subject_id: id} <- rows, uniq: true, do: id

    names =
      Repo.all(
        from p in Ixway.Org.Principal,
          where: p.user_id in ^users,
          select: {type(p.user_id, :binary_id), {p.id, p.display_name}}
      )
      |> Map.new()

    Map.new(rows, fn row ->
      owner =
        case row.scope_kind do
          "individual" ->
            {principal_id, name} = Map.get(names, row.scope_subject_id, {nil, "Unlinked person"})
            %{kind: "person", principal_id: principal_id, name: name}

          _ ->
            %{kind: "service", principal_id: nil, name: "service key"}
        end

      {row.id, owner}
    end)
  end

  defp reviewer?(scope, row) do
    caller = scope.caller

    row.project_id in scope.projects and
      (caller.role in ["owner", "operator"] or
         Enum.any?(
           caller.project_grants,
           &(&1.project_id == row.project_id and &1.role == "project_admin")
         ) or
         (row.scope_kind == "individual" and row.scope_subject_id == caller.actor_id))
  end

  defp summary(row, impact, latest \\ :load) do
    latest =
      if latest == :load,
        do:
          Repo.one(
            from r in IssueReview,
              where: r.issue_id == ^row.id,
              order_by: [desc: r.revision],
              limit: 1,
              select: %{evidence_revision: r.evidence_revision}
          ),
        else: latest

    state = row.review_state || inherited_state(impact)
    wording = Method.wording(row.type_id)

    %{
      id: row.id,
      project_id: row.project_id,
      type_id: row.type_id,
      title: wording.issue_title,
      recommendation: wording.recommendation,
      recommendation_key: row.recommendation_key,
      remediation_target_kind: "unconfirmed",
      scope_kind: row.scope_kind,
      scope_label:
        if(row.scope_kind == "individual",
          do: "Individual work",
          else: "Shared project work"
        ),
      review_state: state,
      review_revision: row.review_revision,
      review_origin: if(row.review_state, do: "issue", else: "examples"),
      verification_state: if(state == "resolved", do: "inconclusive", else: "not_started"),
      evidence_changed:
        not is_nil(latest) and latest.evidence_revision != impact.evidence_revision,
      first_seen_at: impact.first_seen_at,
      last_seen_at: impact.last_seen_at,
      metrics: impact.metrics,
      coverage: impact.coverage
    }
  end

  defp inherited_state(impact) do
    states =
      Map.get(impact, :review_states, Enum.map(impact.examples, & &1.review_state)) |> Enum.uniq()

    case states do
      [state] -> state
      _ -> if("open" in states, do: "open", else: "mixed")
    end
  end

  defp public_review(scope, issue, review, impact) do
    visible =
      Scope.content?(scope) and is_nil(review.redacted_at) and impact.content_supported and
        Enum.all?(review.supporting_finding_ids, &(&1 in impact.supporting_finding_ids)) and
        supported?(scope, issue, review)

    review
    |> Map.take([:revision, :status, :inserted_at])
    |> Map.merge(%{
      rationale: if(visible, do: review.rationale),
      remediation_ref: if(visible, do: review.remediation_ref)
    })
  end

  defp supported?(scope, issue, review) do
    ids = review.supporting_occurrence_ids
    ids != [] and supported_count(scope, issue, ids) == length(ids)
  end

  defp supported_count(scope, issue, ids) do
    base = Scope.requests(scope, issue.project_id)
    cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

    Repo.one(
      from o in Ixway.Efficiency.Occurrence,
        join: f in Finding,
        on: f.id == o.finding_id,
        join: r in subquery(base),
        on: r.id == o.request_id and r.virtual_key_id == f.virtual_key_id,
        join: b in "request_input_blocks",
        on:
          b.gateway_request_id == r.id and b.position == o.position and
            b.block_hash == o.block_hash,
        join: c in "content_blocks",
        on: c.hash == b.block_hash,
        where:
          o.id in ^ids and f.issue_id == ^issue.id and f.project_id == ^issue.project_id and
            r.requested_at >= ^cutoff,
        where: is_nil(c.content_forgotten_at),
        select: count(o.id, :distinct)
    )
  end

  defp optional_text?(value, _max) when value in [nil, ""], do: true
  defp optional_text?(value, max), do: text?(value, max)

  defp text?(value, max),
    do: is_binary(value) and byte_size(value) <= max and String.trim(value) != ""

  defp redact(value) when value in [nil, ""], do: nil
  defp redact(value), do: Redact.scrub(String.trim(value))
end
