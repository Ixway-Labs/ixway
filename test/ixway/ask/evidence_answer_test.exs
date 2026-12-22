defmodule Ixway.Ask.EvidenceAnswerTest do
  use ExUnit.Case, async: true
  alias Ixway.Ask.EvidenceAnswer
  alias Ixway.Query.{Filter, Spec}
  alias Ixway.Query.Presenter.Result

  defp result(entity, rows) do
    %Result{
      result_id: "recorded-result",
      entity: entity,
      spec: %Spec{from: entity, filter: %Filter{}},
      columns: [],
      rows: rows,
      shape: :table,
      truncated: false,
      more: false,
      elapsed_ms: 1,
      row_count: length(rows)
    }
  end

  test "aggregate outputs produce counts, never fabricated artifact records" do
    answer =
      EvidenceAnswer.render(%{
        "recorded-result" => result(:outputs, [%{"kind" => "commit", "count" => 29}])
      })

    assert answer =~ "1 result rows from the outputs query"
    refute answer =~ "recorded output"
    refute answer =~ "- commit:"
    refute answer =~ "nil"
  end

  test "only real UUID records with published kinds can supply fallback artifacts" do
    id = Ecto.UUID.generate()

    answer =
      EvidenceAnswer.render(%{
        "recorded-result" =>
          result(:outputs, [
            %{"id" => "not-a-uuid", "kind" => "commit", "title" => "must not appear"},
            %{"id" => Ecto.UUID.generate(), "kind" => "invented", "title" => "must not appear"},
            %{"id" => id, "kind" => "commit", "title" => "recorded delivery"}
          ])
      })

    assert answer =~ id
    assert answer =~ "recorded delivery"
    refute answer =~ "must not appear"
  end

  test "stored labels cannot create Markdown headings, bold spans or links" do
    id = Ecto.UUID.generate()

    answer =
      EvidenceAnswer.render(%{
        "recorded-result" =>
          result(:outputs, [
            %{
              "id" => id,
              "kind" => "commit",
              "title" => "**bold**\n# heading [link](https://evil.example) `code`"
            }
          ])
      })

    assert answer =~ "`**bold** # heading [link](https://evil.example) ˋcodeˋ`"
    refute answer =~ "\n# heading"
  end

  test "session aggregate prose without a real row ID is not a session record" do
    answer =
      EvidenceAnswer.render(%{
        "recorded-result" => result(:sessions, [%{"purpose" => "must not appear"}])
      })

    refute answer =~ "must not appear"
    refute answer =~ "- Session"
  end
end
