defmodule Ixway.Efficiency.Retention do
  @moduledoc """
  Bounded daily cleanup of efficiency history. Metadata expires thirty days
  after the last observed input; scans and reviews do not extend that clock.
  Reviewer free text is scrubbed once no retained evidence has an open
  content window (all of it forgotten or expired); a finding seen only with
  capture off keeps its notes until the finding itself expires.
  Findings of a key or project that entered privacy mode are deleted too, with
  the project's runs and scans.
  Reads enforce the same boundary immediately, independently of this sweep.
  The immutable public catalog is not traffic and does not expire.
  """
  require Logger
  import Ecto.Query
  alias Ixway.Efficiency.{Finding, Issue, IssueReview, Review, Run, Scan, Schedule}
  alias Ixway.Repo

  @doc "Removes expired scan history in bounded batches up to the cleanup deadline."
  @spec sweep(now :: DateTime.t(), opts :: keyword()) :: non_neg_integer()
  def sweep(now \\ DateTime.utc_now(), opts \\ []) do
    deadline = Keyword.get(opts, :deadline, System.monotonic_time(:millisecond) + 2000)

    if System.monotonic_time(:millisecond) >= deadline do
      0
    else
      remaining = max(min(deadline - System.monotonic_time(:millisecond), 2000), 1)

      {:ok, count} =
        Repo.transaction(
          fn ->
            Repo.query!("SELECT set_config('statement_timeout', $1, true)", [
              Integer.to_string(remaining)
            ])

            Repo.query!("SET LOCAL lock_timeout = '250ms'")
            batch(now)
          end,
          timeout: remaining + 500
        )

      count
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      if Keyword.get(opts, :raise_on_error, false), do: reraise(error, __STACKTRACE__)
      Logger.warning("efficiency retention deferred: #{inspect(error.__struct__)}")
      0
  end

  defp batch(now) do
    cutoff = DateTime.add(now, -30, :day)

    stale =
      from f in Finding,
        where: f.last_seen_at < ^cutoff,
        order_by: f.last_seen_at,
        limit: 100,
        select: f.id

    {deleted, _} = Repo.delete_all(from f in Finding, where: f.id in subquery(stale))

    # Privacy mode turned on after a finding was stored: reads already hide it.
    private =
      from f in Finding,
        join: k in "virtual_keys",
        on: k.id == f.virtual_key_id,
        join: p in "projects",
        on: p.id == f.project_id,
        where: k.privacy_mode or p.privacy_mode,
        limit: 100,
        select: f.id

    {hidden, _} = Repo.delete_all(from f in Finding, where: f.id in subquery(private))
    hidden = hidden + private_history(now)

    old_runs =
      from r in Run,
        where: r.inserted_at < ^cutoff,
        order_by: r.inserted_at,
        limit: 100,
        select: r.id

    {runs, _} = Repo.delete_all(from r in Run, where: r.id in subquery(old_runs))

    expired =
      from r in Review,
        where: is_nil(r.redacted_at),
        where:
          fragment(
            "NOT EXISTS (SELECT 1 FROM efficiency_occurrences o JOIN gateway_requests gr ON gr.id = o.request_id JOIN efficiency_findings f ON f.id = o.finding_id JOIN virtual_keys k ON k.id = f.virtual_key_id AND k.project_id = f.project_id JOIN projects p ON p.id = f.project_id AND p.status = 'active' JOIN request_input_blocks b ON b.gateway_request_id = o.request_id AND b.position = o.position AND b.block_hash = o.block_hash JOIN content_blocks cb ON cb.hash = b.block_hash WHERE o.finding_id = ? AND gr.project_id = f.project_id AND gr.virtual_key_id = f.virtual_key_id AND cb.content_forgotten_at IS NULL)",
            r.finding_id
          ),
        order_by: r.inserted_at,
        limit: 100,
        select: r.id

    {scrubbed, _} =
      Repo.update_all(from(r in Review, where: r.id in subquery(expired)),
        set: [rationale: nil, remediation_ref: nil, redacted_at: now]
      )

    old_scans =
      from s in Scan,
        where: s.window_end < ^cutoff,
        order_by: s.window_end,
        limit: 100,
        select: s.id

    {scans, _} = Repo.delete_all(from s in Scan, where: s.id in subquery(old_scans))

    parent_notes =
      from r in IssueReview,
        where: is_nil(r.redacted_at),
        where:
          fragment(
            "EXISTS (SELECT 1 FROM unnest(?::uuid[]) basis(id) WHERE NOT EXISTS (SELECT 1 FROM efficiency_occurrences o JOIN efficiency_findings f ON f.id = o.finding_id JOIN efficiency_issues i ON i.id = f.issue_id JOIN gateway_requests gr ON gr.id = o.request_id AND gr.project_id = f.project_id AND gr.virtual_key_id = f.virtual_key_id JOIN virtual_keys k ON k.id = f.virtual_key_id AND k.project_id = f.project_id JOIN projects p ON p.id = f.project_id AND p.status = 'active' JOIN request_input_blocks b ON b.gateway_request_id = o.request_id AND b.position = o.position AND b.block_hash = o.block_hash JOIN content_blocks cb ON cb.hash = b.block_hash WHERE o.id = basis.id AND gr.requested_at >= ? AND i.id = ? AND ((i.scope_kind = 'individual' AND k.custody_kind = 'personal' AND k.owner_user_id = i.scope_subject_id) OR (i.scope_kind = 'project' AND k.custody_kind IN ('service','system'))) AND cb.content_forgotten_at IS NULL))",
            r.supporting_occurrence_ids,
            ^cutoff,
            r.issue_id
          ) or
            fragment(
              "EXISTS (SELECT 1 FROM unnest(?::uuid[]) basis(id) WHERE NOT EXISTS (SELECT 1 FROM efficiency_findings f JOIN efficiency_issues i ON i.id = f.issue_id JOIN virtual_keys k ON k.id = f.virtual_key_id AND k.project_id = f.project_id WHERE f.id = basis.id AND i.id = ? AND f.last_seen_at >= ? AND ((i.scope_kind = 'individual' AND k.custody_kind = 'personal' AND k.owner_user_id = i.scope_subject_id) OR (i.scope_kind = 'project' AND k.custody_kind IN ('service','system')))))",
              r.supporting_finding_ids,
              r.issue_id,
              ^cutoff
            ),
        order_by: r.inserted_at,
        limit: 100,
        select: r.id

    {parent_scrubbed, _} =
      Repo.update_all(from(r in IssueReview, where: r.id in subquery(parent_notes)),
        set: [rationale: nil, remediation_ref: nil, redacted_at: now]
      )

    orphaned =
      from i in Issue,
        as: :issue,
        where:
          not exists(
            from f in Finding,
              where: f.issue_id == parent_as(:issue).id and f.last_seen_at >= ^cutoff,
              select: 1
          ),
        limit: 100,
        select: i.id

    {issues, _} = Repo.delete_all(from i in Issue, where: i.id in subquery(orphaned))

    deleted + hidden + runs + scrubbed + scans + parent_scrubbed + issues
  end

  # Scan and run counts describe the private project's traffic. Forgetting how
  # far it was scanned lets the project be read afresh if privacy mode ends.
  defp private_history(now) do
    private = from p in "projects", where: p.privacy_mode, select: p.id

    Repo.update_all(
      from(s in Schedule,
        where: s.project_id in subquery(private),
        where: not is_nil(s.last_incremental_end) or not is_nil(s.last_refresh_at)
      ),
      set: [last_incremental_end: nil, last_refresh_at: nil, updated_at: now]
    )

    [Run, Scan]
    |> Enum.map(fn schema ->
      rows =
        from r in schema, where: r.project_id in subquery(private), limit: 100, select: r.id

      {count, _} = Repo.delete_all(from r in schema, where: r.id in subquery(rows))
      count
    end)
    |> Enum.sum()
  end
end
