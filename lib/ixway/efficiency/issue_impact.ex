defmodule Ixway.Efficiency.IssueImpact do
  @moduledoc """
  Current-authority impact of an issue's supporting findings.

  Stored issue membership grants no access. Every read checks current project,
  credential custody, caller scope and reconstructed input references. Positions
  are unioned before aggregation; whole-request accounting is counted once across
  all children. Unknown costs and counts never become zero or claimed savings.

  At most 500 children and 20,000 distinct retained positions contribute. Up to
  50 examples use a separate 20,000-row membership budget, avoiding a potentially
  unbounded array of child IDs on each position. Every cap is disclosed. Returned
  supporting IDs and revision are internal review guards, not public evidence.
  """
  import Ecto.Query

  alias Ixway.Efficiency.{
    Accounting,
    Finding,
    Issue,
    Method,
    Occurrence,
    Presentation,
    Replay,
    Scope
  }

  alias Ixway.Observe.ContentBlock
  alias Ixway.Query.Scope, as: QueryScope
  alias Ixway.Repo

  @child_limit 500
  @position_limit 20_000
  @example_limit 50

  @spec read(QueryScope.t(), Issue.t()) :: map()
  @doc "Measures the issue's visible supporting findings within the optional report period."
  @spec read(
          scope :: QueryScope.t(),
          issue :: Issue.t(),
          bounds :: {DateTime.t(), DateTime.t()} | nil
        ) :: map()
  def read(scope, issue, bounds \\ nil) do
    scope = QueryScope.refresh(scope)
    selected = children(scope, issue, bounds)
    children = Enum.take(selected, @child_limit)
    base = Scope.requests(scope, issue.project_id) |> within(:requested_at, bounds)
    evidence = evidence(base, children)
    found = union_positions(evidence)
    positions = Enum.take(found, @position_limit)
    requests = Accounting.requests(scope, issue.project_id, positions)
    overflow = length(found) > @position_limit
    examples = examples(children, positions, requests, overflow)
    unavailable = unavailable?(scope, positions, children, bounds)

    coverage = %{
      partial: length(selected) > @child_limit or length(found) > @position_limit or unavailable,
      evidence_unavailable: unavailable,
      child_limit_reached: length(selected) > @child_limit,
      position_limit_reached: length(found) > @position_limit,
      examples_partial: examples.partial,
      examples_limit_reached: length(children) > @example_limit,
      supporting_findings: length(children),
      examples_total: length(children),
      examples_shown: length(examples.rows),
      retained_positions: length(positions),
      scope: "currently authorized retained input positions; capped counts are lower bounds"
    }

    metrics =
      metrics(issue.type_id, positions, requests)
      |> Map.put("example_count", length(children))
      |> Map.put("result_count", positions |> Enum.uniq_by(& &1.block_hash) |> length())
      |> Map.put("later_requests_in_retained_window", nil)

    %{
      metrics: metrics,
      coverage: coverage,
      examples: examples.rows,
      evidence_revision: revision(children, positions, metrics),
      supporting_finding_ids: Enum.map(children, & &1.id),
      review_states: Enum.map(children, & &1.review_state),
      supporting_occurrence_ids: Enum.map(positions, & &1.id),
      content_supported: content_supported?(scope, coverage, children, positions),
      first_seen_at: first_seen(positions),
      last_seen_at: last_seen(positions)
    }
  end

  defp children(scope, issue, bounds) do
    if Scope.allowed?(scope, issue.project_id) do
      cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

      from(f in Finding,
        join: k in "virtual_keys",
        on: k.id == f.virtual_key_id and k.project_id == f.project_id,
        join: p in "projects",
        on: p.id == f.project_id and p.status == "active",
        where:
          f.issue_id == ^issue.id and f.project_id == ^issue.project_id and
            f.type_id == ^issue.type_id and f.last_seen_at >= ^cutoff,
        order_by: [desc: f.last_seen_at, asc: f.id],
        limit: ^(@child_limit + 1)
      )
      |> within(:last_seen_at, bounds)
      |> authority(scope, issue.project_id)
      |> membership(issue)
      |> all()
    else
      []
    end
  end

  @doc "Narrows an authorized evidence query to the report period."
  @spec within(
          query :: Ecto.Query.t(),
          field :: atom(),
          bounds :: {DateTime.t(), DateTime.t()} | nil
        ) :: Ecto.Query.t()
  def within(query, _field, nil), do: query

  def within(query, field, {from, to}),
    do: where(query, [r], field(r, ^field) >= ^from and field(r, ^field) < ^to)

  defp authority(query, scope, project_id) do
    where(
      query,
      [_f, k],
      ^scope.system or ^(project_id in scope.aggregate_projects) or
        (k.custody_kind == "personal" and
           k.owner_user_id in type(^List.wrap(scope.self_owner), {:array, :binary_id}))
    )
  end

  defp membership(query, %{scope_kind: "individual", scope_subject_id: owner})
       when is_binary(owner) do
    where(
      query,
      [_f, k],
      k.custody_kind == "personal" and k.owner_user_id == type(^owner, :binary_id)
    )
  end

  defp membership(query, %{scope_kind: "project", scope_subject_id: id, project_id: id}),
    do: where(query, [_f, k], k.custody_kind in ["service", "system"])

  defp membership(query, _issue), do: where(query, false)

  defp evidence(base, children) do
    ids = Enum.map(children, & &1.id)
    cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

    requests = authorized_requests(base, ids, cutoff)
    inputs = reconstructed_inputs()
    occurrence = occurrence_for_input(ids)

    query =
      from(b in "impact_input_positions",
        as: :impact_input,
        inner_lateral_join: o in subquery(occurrence),
        on: true,
        join: c in ContentBlock,
        on: c.hash == b.block_hash,
        select: %{
          id: o.id,
          finding_id: o.finding_id,
          request_id: type(b.request_id, :binary_id),
          virtual_key_id: type(b.virtual_key_id, :binary_id),
          position: b.position,
          block_hash: b.block_hash,
          requested_at: type(b.requested_at, :utc_datetime_usec),
          stored_bytes: c.byte_len,
          local_tokens: c.token_len,
          tokenizer:
            fragment("CASE WHEN octet_length(?) <= 1024 THEN ? END", c.tokenizer, c.tokenizer),
          content_present: not is_nil(c.content),
          content_omitted: c.content_omitted,
          content_forgotten_at: c.content_forgotten_at
        }
      )

    query
    |> with_cte("impact_requests", as: ^requests, materialized: true)
    |> with_cte("impact_input_positions", as: ^inputs, materialized: true)
  end

  # Reconstruct once, then probe occurrences by the exact input tuple. Filter
  # behind OFFSET 0 before choosing a witness: otherwise ORDER BY id LIMIT 1
  # can favor the UUID primary key and filter a finding's history per position.
  # The fence also keeps example membership lateral under low cardinality
  # estimates, instead of rescanning the unindexed position array per occurrence.
  defp occurrences_for_input(ids) do
    from(o in Occurrence,
      join: f in Finding,
      on: f.id == o.finding_id and f.virtual_key_id == parent_as(:impact_input).virtual_key_id,
      where:
        o.finding_id in ^ids and o.request_id == parent_as(:impact_input).request_id and
          o.position == parent_as(:impact_input).position and
          o.block_hash == parent_as(:impact_input).block_hash,
      offset: 0,
      select: %{
        id: o.id,
        finding_id: o.finding_id,
        request_id: o.request_id,
        position: o.position,
        block_hash: o.block_hash
      }
    )
  end

  defp occurrence_for_input(ids) do
    from(o in subquery(occurrences_for_input(ids)),
      order_by: [asc: o.id],
      limit: 1,
      select: %{id: o.id, finding_id: o.finding_id}
    )
  end

  # Reconstruct once per authorized request, not once per stored occurrence.
  # An input can carry thousands of result positions; a correlated probe per
  # position repeatedly traverses the same sequence under unfavorable plans.
  defp authorized_requests(base, ids, cutoff) do
    from(r in subquery(base),
      join: o in Occurrence,
      on: o.request_id == r.id,
      join: f in Finding,
      on: f.id == o.finding_id and f.virtual_key_id == r.virtual_key_id,
      where: o.finding_id in ^ids and r.requested_at >= ^cutoff,
      distinct: true,
      select: %{id: r.id, virtual_key_id: r.virtual_key_id, requested_at: r.requested_at}
    )
  end

  defp reconstructed_inputs do
    from(r in "impact_requests",
      join: b in "request_input_blocks",
      on: b.gateway_request_id == r.id,
      select: %{
        request_id: r.id,
        virtual_key_id: r.virtual_key_id,
        requested_at: r.requested_at,
        position: b.position,
        block_hash: b.block_hash
      }
    )
  end

  defp union_positions(evidence) do
    unique =
      from(o in subquery(evidence),
        distinct: [o.request_id, o.position, o.block_hash],
        order_by: [o.request_id, o.position, o.block_hash, o.id]
      )

    from(o in subquery(unique),
      order_by: [desc: o.requested_at, asc: o.request_id, asc: o.position, asc: o.block_hash],
      limit: ^(@position_limit + 1)
    )
    |> all()
  end

  defp unavailable?(scope, positions, children, bounds) do
    ids = Enum.map(children, & &1.id)

    cutoff =
      DateTime.add(DateTime.utc_now(), -min(30, scope.read_policy["query.max_window_days"]), :day)

    expected =
      from(o in Occurrence,
        where: o.finding_id in ^ids and o.requested_at >= ^cutoff,
        distinct: [o.request_id, o.position, o.block_hash],
        select: %{request_id: o.request_id, position: o.position, block_hash: o.block_hash},
        limit: ^(@position_limit + 1)
      )
      |> within(:requested_at, bounds)
      |> all()

    retained = MapSet.new(positions, &footprint/1)
    Enum.any?(expected, &(not MapSet.member?(retained, footprint(&1))))
  end

  defp examples(children, positions, requests, overflow) do
    selected = Enum.take(children, @example_limit)

    memberships =
      from([p, o] in memberships(selected, positions),
        order_by: [o.finding_id, p.ordinal],
        select: %{
          finding_id: o.finding_id,
          request_id: o.request_id,
          position: o.position,
          block_hash: o.block_hash
        },
        limit: ^(@position_limit + 1)
      )
      |> all()

    footprints = Map.new(positions, &{footprint(&1), &1})

    grouped =
      memberships
      |> Enum.take(@position_limit)
      |> Enum.group_by(& &1.finding_id, &Map.fetch!(footprints, footprint(&1)))

    rows =
      Enum.map(selected, fn child ->
        occurrences = Map.get(grouped, child.id, [])
        ids = MapSet.new(occurrences, & &1.request_id)
        accounting = Enum.filter(requests, &MapSet.member?(ids, &1.id))
        example(child, occurrences, accounting)
      end)

    %{rows: rows, partial: overflow or length(memberships) > @position_limit}
  end

  # The union already validated these exact footprints against current authority
  # and full input reconstruction. Reuse that bounded evidence instead of walking
  # every sequence again for examples and child-content presence. Key equality
  # still matters: a forged child on another key cannot borrow a valid footprint.
  # Ordinality preserves the union's current request-clock ordering rather than
  # substituting the occurrence snapshot's potentially stale clock.
  defp memberships(children, positions) do
    ids = Enum.map(children, & &1.id)
    request_ids = Enum.map(positions, &Ecto.UUID.dump!(&1.request_id))
    key_ids = Enum.map(positions, &Ecto.UUID.dump!(&1.virtual_key_id))
    offsets = Enum.map(positions, & &1.position)
    hashes = Enum.map(positions, & &1.block_hash)

    from(
      p in fragment(
        "SELECT * FROM unnest(?::uuid[], ?::uuid[], ?::integer[], ?::bytea[]) WITH ORDINALITY AS p(request_id, virtual_key_id, position, block_hash, ordinal)",
        ^request_ids,
        ^key_ids,
        ^offsets,
        ^hashes
      ),
      as: :impact_input,
      inner_lateral_join: o in subquery(occurrences_for_input(ids)),
      on: true
    )
  end

  defp example(child, positions, requests) do
    %{
      id: child.id,
      project_id: child.project_id,
      type_id: child.type_id,
      type_version: child.type_version,
      title: Method.wording(child.type_id).finding_title,
      source: child.source,
      review_state: child.review_state,
      review_revision: child.review_revision,
      verification_state: child.verification_state,
      observation_state: if(positions == [], do: "unavailable", else: "retained"),
      observation_confidence: "observed",
      avoidability_confidence: "unknown",
      first_seen_at: first_seen(positions),
      last_seen_at: last_seen(positions),
      metrics: metrics(child.type_id, positions, requests)
    }
  end

  defp metrics(type_id, positions, requests) do
    Presentation.metrics(type_id, positions, requests)
    |> Map.put(
      "accounting_basis",
      "union of retained input positions; unique whole-request usage and associated cost, not result savings"
    )
  end

  defp content_supported?(scope, coverage, children, positions) do
    if Scope.content?(scope) and children != [] and positions != [] and not coverage.partial and
         Enum.all?(positions, &content_available?/1) do
      content_children =
        from([_p, o] in memberships(children, positions),
          distinct: o.finding_id,
          select: o.finding_id,
          limit: ^@child_limit
        )
        |> all()

      length(content_children) == length(children)
    else
      false
    end
  end

  # Review prose is the reviewer's own words, not the evidence's bytes: it is
  # supported while every position's content window is open, captured or
  # not, and withdrawn once any has been forgotten.
  defp content_available?(o), do: is_nil(o.content_forgotten_at)

  defp revision(children, positions, metrics) do
    membership = children |> Enum.map(&[&1.id, &1.review_revision]) |> Enum.sort()

    footprints =
      positions
      |> Enum.map(
        &[
          &1.request_id,
          &1.position,
          Base.encode16(&1.block_hash),
          &1.stored_bytes,
          &1.local_tokens,
          &1.tokenizer
        ]
      )
      |> Enum.sort()

    Replay.digest(["issue-impact.v1", membership, footprints, metrics])
  end

  defp footprint(o), do: {o.request_id, o.position, o.block_hash}
  defp first_seen([]), do: nil
  defp first_seen(positions), do: positions |> Enum.map(& &1.requested_at) |> Enum.min(DateTime)
  defp last_seen([]), do: nil
  defp last_seen(positions), do: positions |> Enum.map(& &1.requested_at) |> Enum.max(DateTime)
  defp all(query), do: Repo.all(query, timeout: 5_000, prepare: :unnamed)
end
