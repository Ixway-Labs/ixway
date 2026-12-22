defmodule IxwayWeb.AskEvidenceTest do
  use IxwayWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias Ixway.Query.{Presenter.Result, Spec}
  alias IxwayWeb.{AskAnswer, AskEvidence}

  defp result(rows, opts \\ []) do
    {:ok, spec} = Spec.parse(%{"from" => "outputs"})

    struct!(
      Result,
      Keyword.merge(
        [
          result_id: "held",
          entity: :outputs,
          spec: spec,
          columns:
            Enum.map(
              ["id", "title", "observed_at", "locator"],
              &%{name: &1, kind: :dimension, type: :string, unit: nil, field: nil}
            ),
          rows: rows,
          shape: :table,
          truncated: false,
          elapsed_ms: 1,
          row_count: length(rows)
        ],
        opts
      )
    )
  end

  test "work summary discloses label availability separately from recorded outputs" do
    coverage = %{
      population: "Scoped request activity",
      request_classes: [],
      active_sessions_returned: 2,
      session_narratives_returned: 0,
      labeled_turns_returned: 0,
      turns_returned: 3,
      work_products_returned: 0,
      outputs_returned: 4,
      partial: true,
      limitations: ["No narratives were available; outputs still exist."]
    }

    html = render_component(&AskEvidence.summary/1, id: "ask-drawer-coverage", coverage: coverage)
    assert html =~ "Session narratives available"
    assert html =~ "Recorded outputs"
    assert html =~ "Partial evidence"
    assert html =~ "outputs still exist"
  end

  test "coverage distinguishes held rows from the smaller model packet" do
    coverage = %{
      population: "Scoped",
      request_classes: [],
      active_sessions_returned: 7,
      session_narratives_returned: 0,
      labeled_turns_returned: 0,
      turns_returned: 7,
      work_products_returned: 7,
      outputs_returned: 7,
      partial: true,
      limitations: []
    }

    coverage =
      Map.put(coverage, :section_counts, %{
        outputs: %{held_rows: 29, model_rows: 7},
        turns: %{held_rows: 1000, model_rows: 7},
        work_products: %{held_rows: 232, model_rows: 7}
      })

    html = render_component(&AskEvidence.summary/1, id: "counts", coverage: coverage)
    assert html =~ "29 held · 7 model-visible"
    assert html =~ "1000 held · 7 model-visible"
    assert html =~ "232 held · 7 model-visible"
  end

  test "bounded preview keeps recent commits ahead of file outputs" do
    files =
      for n <- 1..13,
          do: %{"kind" => "file", "title" => "file #{n}", "observed_at" => "2026-10-01T00:00:00Z"}

    commits = [
      %{"kind" => "commit", "title" => "F1", "observed_at" => "2026-10-03T00:00:00Z"},
      %{"kind" => "commit", "title" => "Earlier commit", "observed_at" => "2026-10-02T00:00:00Z"}
    ]

    assert Enum.take(AskEvidence.preview_rows(result(files ++ commits)), 2) == commits
  end

  test "aggregated outputs do not fabricate recorded work cards" do
    html =
      render_component(&AskEvidence.records/1,
        id: "records",
        result: result([%{"kind" => "commit", "count" => 8}])
      )

    refute html =~ "Recorded output"
    refute html =~ "Recorded work"
  end

  test "coverage distinguishes an empty query from a conclusion about work" do
    html = render_component(&AskEvidence.coverage/1, id: "coverage", result: result([]))
    assert html =~ "No matching rows"
    assert html =~ "does not establish that no work happened"
    assert html =~ "Unqueried sources"
  end

  test "partial selection and planner notes are disclosed" do
    html =
      render_component(&AskEvidence.coverage/1,
        id: "coverage",
        result: result([%{}], truncated: true, notes: ["Persons withheld by scope"])
      )

    assert html =~ "Partial result"
    assert html =~ "Persons withheld by scope"

    html =
      render_component(&AskEvidence.coverage/1, id: "coverage", result: result([%{}], more: true))

    assert html =~ "Limited selection"
  end

  test "chronological records link returned identities while locators remain escaped text" do
    id = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"
    forged = "bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb"

    rows = [
      %{
        "id" => id,
        "title" => "Later",
        "observed_at" => "2026-10-02T00:00:00Z",
        "locator" => "javascript:alert(1)"
      },
      %{
        "id" => "cccccccc-cccc-4ccc-cccc-cccccccccccc",
        "title" => "Earlier <script>",
        "observed_at" => "2026-10-01T00:00:00Z",
        "locator" => "https://example.com"
      },
      %{"title" => forged}
    ]

    held = result(rows)

    html =
      render_component(&AskEvidence.records/1,
        id: "ask-drawer-records",
        result: held,
        targets: AskAnswer.targets([], %{"held" => held})
      )

    assert html =~ "/outputs/#{id}"
    refute html =~ "href=\"javascript:"
    refute html =~ "href=\"https://example.com"
    refute html =~ "/outputs/#{forged}"
    assert html =~ "&lt;script&gt;"

    assert Enum.map(AskEvidence.ordered_rows(held), & &1["title"]) == [
             "Earlier <script>",
             "Later",
             forged
           ]

    assert html =~ "ask-drawer-records-record-0"
  end
end
