defmodule Ixway.Routing.Intelligence.Report do
  @moduledoc """
  Bounded judgment evidence and ledger coverage. Candidate probabilities are
  forecasts, not quality labels. Optional independent labels produce a Brier
  score per question; mixed model/profile revisions remain separate cohorts.
  Report-only calls never perform inference or mutate live caches.
  """
  import Ecto.Query
  alias Ixway.Access
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.Judgment

  @doc """
  Browser evidence respects current people disclosure; synthetic probes contain
  no human request. A display read: it re-reads current authority but takes no
  authority lock, so contention elsewhere cannot hold up the Judges page.
  """
  @spec for_caller(caller :: Ixway.Accounts.Scope.t(), opts :: keyword()) :: map()
  def for_caller(caller, opts \\ []) do
    current = Access.current(caller)
    operator = Access.allowed?(current, :operator_read)
    projects = if operator, do: Access.projects(current, :people_read), else: []
    run(Keyword.merge(opts, project_ids: projects, include_probes: operator))
  end

  @doc "Summarizes recent unarchived judgments and their corresponding usage evidence under the supplied filters."
  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 50) |> max(1) |> min(500)

    query =
      from j in Judgment,
        where: is_nil(j.archived_at),
        order_by: [desc: j.inserted_at, desc: j.id]

    query = if opts[:intent], do: from(j in query, where: j.intent == ^opts[:intent]), else: query

    query =
      if opts[:source],
        do: from(j in query, where: j.source == ^opts[:source]),
        else: from(j in query, where: j.source in ~w(live offline probe))

    query = scope_query(query, opts)

    query =
      if opts[:generation],
        do: from(j in query, where: j.generation == ^opts[:generation]),
        else: query

    query =
      if opts[:request_ids],
        do: from(j in query, where: j.request_id in ^opts[:request_ids]),
        else: query

    found = Repo.all(from j in query, limit: ^(limit + 1))
    rows = Enum.take(found, limit)
    ledger_ids = Enum.map(rows, & &1.judge_request_id) |> Enum.reject(&is_nil/1)

    ledger =
      Repo.all(
        from r in RequestRecord,
          where: r.id in ^ledger_ids,
          select: {r.id, map(r, [:cost_usd, :unpriced, :status])}
      )
      |> Map.new()

    items = Enum.map(rows, &item(&1, ledger))

    %{
      rows: items,
      truncated: length(found) > limit,
      limit: limit,
      verdicts: Enum.frequencies_by(rows, & &1.verdict),
      cohorts: Enum.frequencies_by(rows, &(&1.profile_revision <> ":" <> &1.question_revision)),
      ledger_missing:
        Enum.count(rows, &(&1.judge_request_id && not Map.has_key?(ledger, &1.judge_request_id))),
      unpriced: Enum.count(items, &(&1.cost_state == "unpriced")),
      cost_usd:
        items
        |> Enum.flat_map(&if(&1.cost_usd, do: [Decimal.new(&1.cost_usd)], else: []))
        |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
        |> Decimal.to_string(),
      calibration: calibration(rows, Keyword.get(opts, :labels, %{})),
      interpretation:
        "Declared-rate observed judgment cost only. Routing savings and model quality require independently labeled downstream outcomes; no efficacy claim follows from a successful API call."
    }
  end

  defp scope_query(query, opts) do
    case Keyword.fetch(opts, :project_ids) do
      {:ok, projects} ->
        probes = Keyword.get(opts, :include_probes, false)
        from j in query, where: j.project_id in ^projects or (^probes and j.source == "probe")

      :error ->
        query
    end
  end

  defp item(row, ledger) do
    charge = ledger[row.judge_request_id]

    row
    |> Map.from_struct()
    |> Map.drop([:__meta__, :claim_key])
    |> Map.put(:cost_usd, if(charge && charge.cost_usd, do: Decimal.to_string(charge.cost_usd)))
    |> Map.put(
      :cost_state,
      cond do
        is_nil(row.judge_request_id) -> "not_attempted"
        is_nil(charge) -> "pending_ledger"
        charge.unpriced -> "unpriced"
        true -> "priced"
      end
    )
  end

  # labels: request UUID -> question id -> binary 0/1 outcome. For answer
  # Choice use "adequacy.escalate". Labels must come from an independent
  # reviewer/verifier; the API's own answer is not a label.
  defp calibration(rows, labels) do
    errors =
      for row <- rows,
          {question, label} <- Map.get(labels, row.request_id, %{}),
          label in [0, 1],
          score = score(row.answers, question),
          is_number(score),
          do: %{
            cohort: row.profile_revision <> ":" <> row.question_revision,
            question: question,
            error: :math.pow(score - label, 2)
          }

    errors
    |> Enum.group_by(&{&1.cohort, &1.question})
    |> Enum.map(fn {{cohort, question}, entries} ->
      %{
        cohort: cohort,
        question: question,
        labeled: length(entries),
        brier: Enum.sum(Enum.map(entries, & &1.error)) / length(entries)
      }
    end)
    |> Enum.sort_by(&{&1.cohort, &1.question})
  end

  defp score(answers, "adequacy.escalate"),
    do: get_in(answers, ["adequacy", "probabilities", "escalate"])

  defp score(answers, question), do: get_in(answers, [question, "noul"])
end
