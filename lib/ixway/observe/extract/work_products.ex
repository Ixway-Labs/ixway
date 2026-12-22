defmodule Ixway.Observe.Extract.WorkProducts do
  @moduledoc """
  Audit invariants for the work-product ledger (ADR-0015 both ways):
  every row resolves to an insight, and hard kinds carry deterministic or
  confirmed evidence.

  Both are enforced upstream — foreign keys guarantee a non-nil reference
  exists, the changeset and the Labeler's reconciliation refuse LLM-invented
  hard kinds — so a finding here means a row was written around that
  machinery. Hard-kind membership is judged by the *current*
  `Taxonomy.hard_kind?/1`: rows labeled under an older taxonomy may flag, and
  that is the point — descriptive findings, read rather than gated on.

  ## Its parent is the insight, not the turn (ADR-0035)

  The check used to ask whether a row *"references an existing turn or
  call"*, and that was the wrong question. `turn_id` and `tool_call_id` are
  audit conveniences that nilify on delete; a work product's parent is its
  **insight**, which cascades. Re-deriving a session deletes its messages, so
  those two columns go NULL by design while nothing at all is wrong — and the
  old phrasing then printed one finding per row. On the repair that motivated
  ADR-0035 that was 685 of 690 findings, burying the two that mattered.

  So the flag is now "resolves to an insight", which holds at 100% and would
  have caught a real orphan, and the rows hanging off a superseded label are
  reported as a **counted note** instead — a fact about what a re-derive
  cost, not a defect.
  """

  import Ecto.Query

  alias Ixway.Observe.Extract.{LabeledTurn, Taxonomy, TurnInsight, WorkProduct}
  alias Ixway.Repo

  @doc """
  The work-product audit invariants, scoped like every audit check.

  `detail: true` lists the members of the counted classes instead of only
  counting them — ADR-0035 keeps the per-row walk available, behind a flag,
  for anyone who wants it.
  """
  @spec integrity_findings(since :: DateTime.t() | nil, opts :: keyword()) ::
          [String.t() | {:note, String.t()}]
  def integrity_findings(since, opts \\ []) do
    unresolved(since) ++ hard_without_evidence(since) ++ superseded(since, opts)
  end

  # The foreign key cascades, so an unresolvable reference can only be a NULL
  # one: a row written without the insight that explains it.
  defp unresolved(since) do
    Repo.all(
      from wp in since_scope(since),
        where: is_nil(wp.turn_insight_id),
        select: {type(wp.id, Ecto.UUID), wp.kind}
    )
    |> Enum.map(fn {id, kind} ->
      "work product #{id} (#{kind}) resolves to no insight"
    end)
  end

  defp superseded(since, opts) do
    ids =
      Repo.all(
        from wp in since_scope(since),
          join: ti in TurnInsight,
          on: ti.id == wp.turn_insight_id,
          left_join: lt in LabeledTurn,
          on: lt.turn_insight_id == ti.id,
          where: is_nil(lt.id),
          select: type(wp.id, Ecto.UUID)
      )

    case ids do
      [] ->
        []

      _residue ->
        [
          {:note,
           "#{length(ids)} work product(s) hang off a label that anchors nothing — " <>
             "history, not corruption; they are collected with their insight when the " <>
             "content's retention window expires"}
          | detail_notes(ids, opts)
        ]
    end
  end

  defp detail_notes(ids, opts) do
    if opts[:detail], do: Enum.map(ids, &{:note, "  work product #{&1}"}), else: []
  end

  defp hard_without_evidence(since) do
    hard_kinds = Enum.filter(Taxonomy.kind_names(), &Taxonomy.hard_kind?/1)

    Repo.all(
      from wp in since_scope(since),
        where: wp.kind in ^hard_kinds and wp.source == "llm",
        select: {type(wp.id, Ecto.UUID), wp.kind}
    )
    |> Enum.map(fn {id, kind} ->
      "work product #{id} claims hard kind #{kind} on llm evidence alone"
    end)
  end

  defp since_scope(nil), do: WorkProduct
  defp since_scope(since), do: from(wp in WorkProduct, where: wp.inserted_at >= ^since)
end
