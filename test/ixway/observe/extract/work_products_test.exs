defmodule Ixway.Observe.Extract.WorkProductsTest do
  @moduledoc """
  The work-product audit invariants (ADR-0015 both ways): every work-product row
  resolves to an insight, and hard kinds carry
  `source ∈ {deterministic, confirmed}`. Both are enforced upstream — FKs,
  changesets, reconciliation — so these findings exist to catch rows written
  around that machinery.

  The first invariant used to read *"references an existing turn or call"*,
  and ADR-0035 corrected it: `turn_id` nilifies on a re-derive by design, so
  that phrasing printed one finding per row for 685 rows that were fine while
  burying the two findings that were not. A work product's parent is its
  insight, and rows whose insight anchors nothing are counted, not listed.
  """

  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Observe.Extract.WorkProducts
  alias Ixway.Observe.Message
  alias Ixway.TreeCorpus

  test "rows resolving to an anchored insight produce no findings" do
    TreeCorpus.seed_and_derive()

    insight = insert_insight(anchored_to: any_turn_id())
    insert_product(%{kind: "commit", source: "deterministic", turn_insight_id: insight})
    insert_product(%{kind: "answer", source: "llm", turn_insight_id: insight})

    assert WorkProducts.integrity_findings(nil) == []
  end

  test "a row resolving to no insight is flagged" do
    id = insert_product(%{kind: "answer", source: "llm", turn_insight_id: nil})

    assert [finding] = WorkProducts.integrity_findings(nil)
    assert finding =~ id
    assert finding =~ "resolves to no insight"
  end

  test "a row whose insight anchors nothing is a counted note, not a finding" do
    # The 685-row flood ADR-0035 exists to stop. A re-derive deletes the
    # messages, `labeled_turns` cascades, and the label survives describing
    # content no live turn carries — history, with a number attached.
    TreeCorpus.seed_and_derive()

    insight = insert_insight(anchored_to: nil)
    insert_product(%{kind: "answer", source: "llm", turn_insight_id: insight})

    assert [{:note, note}] = WorkProducts.integrity_findings(nil)
    assert note =~ "1 work product(s) hang off a label that anchors nothing"
  end

  test "--detail lists the members of the counted class" do
    TreeCorpus.seed_and_derive()

    insight = insert_insight(anchored_to: nil)
    id = insert_product(%{kind: "answer", source: "llm", turn_insight_id: insight})

    assert [{:note, _count}, {:note, detail}] =
             WorkProducts.integrity_findings(nil, detail: true)

    assert detail =~ id
  end

  test "a hard kind wearing llm evidence is flagged" do
    TreeCorpus.seed_and_derive()

    insight = insert_insight(anchored_to: any_turn_id())
    id = insert_product(%{kind: "commit", source: "llm", turn_insight_id: insight})

    assert [finding] = WorkProducts.integrity_findings(nil)
    assert finding =~ id
    assert finding =~ "hard kind"
  end

  test "since scopes the findings" do
    insert_product(%{kind: "answer", source: "llm", turn_insight_id: nil})

    assert WorkProducts.integrity_findings(nil) != []
    assert WorkProducts.integrity_findings(DateTime.add(DateTime.utc_now(), 60)) == []
  end

  # Around the changeset on purpose: these invariants exist for rows the
  # changeset never saw.
  defp insert_product(attrs) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    row =
      Map.merge(
        %{
          id: Ecto.UUID.dump!(id),
          turn_id: nil,
          tool_call_id: nil,
          title: nil,
          detail: nil,
          refs: %{},
          inserted_at: now,
          updated_at: now
        },
        Map.update!(attrs, :turn_insight_id, fn
          nil -> nil
          insight_id -> Ecto.UUID.dump!(insight_id)
        end)
      )

    {1, _} = Repo.insert_all("work_products", [row])
    id
  end

  defp insert_insight(anchored_to: turn_id) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    {1, _} =
      Repo.insert_all("turn_insights", [
        %{
          id: Ecto.UUID.dump!(id),
          digest_hash: :crypto.hash(:sha256, id),
          summary: "a label",
          activity: "implement",
          domain: "backend",
          keywords: [],
          model_id: "test-model",
          backend_id: "test-backend",
          taxonomy_version: "1",
          inserted_at: now,
          updated_at: now
        }
      ])

    if turn_id do
      {1, _} =
        Repo.insert_all("labeled_turns", [
          %{
            id: Ecto.UUID.bingenerate(),
            turn_id: Ecto.UUID.dump!(turn_id),
            turn_insight_id: Ecto.UUID.dump!(id),
            inserted_at: now
          }
        ])
    end

    id
  end

  defp any_turn_id do
    Repo.one!(
      from m in Message,
        where: m.turn_boundary,
        limit: 1,
        select: type(m.turn_id, Ecto.UUID)
    )
  end
end
