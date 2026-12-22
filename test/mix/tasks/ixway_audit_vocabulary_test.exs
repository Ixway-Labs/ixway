defmodule Mix.Tasks.Ixway.AuditVocabularyTest do
  @moduledoc """
  The dimension-vocabulary check: a stored value the filter vocabulary
  cannot name is a finding, and a value it can name is not. Rows are written
  directly, as the audit reads them — the rows it exists to find are the
  ones the current writers never mint.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Observe.Extract.TurnInsight
  alias Ixway.Observe.{RequestRecord, Vocabulary}
  alias Ixway.Query.Model
  alias Mix.Tasks.Ixway.Audit

  test "the check covers every enum column the dashboards bind, and the product kind" do
    checked = Vocabulary.checked()
    columns = Enum.map(checked, fn {schema, column, _field} -> {schema, column} end)

    assert {RequestRecord, :status} in columns
    assert {RequestRecord, :request_class} in columns
    assert {RequestRecord, :cache_miss_class} in columns
    assert {TurnInsight, :activity} in columns
    assert {Ixway.Observe.Extract.SessionInsight, :archetype} in columns
    assert {Ixway.Observe.Extract.WorkProduct, :kind} in columns

    # Every checked field resolves to a closed list the audit can compare to.
    for {_schema, _column, field} <- checked do
      assert field.type == :enum
      assert is_list(Model.options(field))
    end
  end

  test "a request whose status the vocabulary cannot name is a finding" do
    seed_request!(status: "weird")

    assert [finding] = findings()
    assert finding =~ "gateway_requests.status"
    assert finding =~ "weird"
  end

  test "a turn label outside the taxonomy is a finding, and one inside is not" do
    Repo.insert!(%TurnInsight{
      digest_hash: :crypto.hash(:sha256, "vocab-in"),
      summary: "in vocabulary",
      activity: "fix",
      domain: "software",
      model_id: "m",
      backend_id: "b",
      taxonomy_version: "t"
    })

    assert findings() == []

    Repo.insert!(%TurnInsight{
      digest_hash: :crypto.hash(:sha256, "vocab-out"),
      summary: "out of vocabulary",
      activity: "juggle",
      domain: "software",
      model_id: "m",
      backend_id: "b",
      taxonomy_version: "t"
    })

    assert [finding] = findings()
    assert finding =~ "turn_insights.activity"
    assert finding =~ "juggle"
  end

  test "a value the vocabulary names, and a null, are not findings" do
    seed_request!(status: "ok", request_class: "main")
    seed_request!(status: "upstream_error", request_class: nil)

    assert findings() == []
  end

  test "the audit task runs it as a named check" do
    seed_request!(status: "weird")

    assert [_finding] =
             Audit.findings()
             |> Enum.find_value([], fn {name, found} ->
               name == "dimension vocabulary" && found
             end)
  end

  defp findings, do: Vocabulary.findings()

  defp seed_request!(opts) do
    now = DateTime.utc_now()
    unique = System.unique_integer([:positive])

    Repo.insert!(%RequestRecord{
      requested_model: "m",
      resolved_model: "m",
      backend_id: "b",
      status: Keyword.get(opts, :status, "ok"),
      request_class: Keyword.get(opts, :request_class, "main"),
      requested_at: now,
      completed_at: now,
      unpriced: true,
      idempotency_key: :crypto.hash(:sha256, "vocab-#{unique}"),
      chain_id: "vocab-#{unique}",
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "vocab-row-#{unique}"),
      hash_version: 1,
      inserted_at: now
    })
  end
end
