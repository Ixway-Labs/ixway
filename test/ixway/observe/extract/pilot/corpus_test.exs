defmodule Ixway.Observe.Extract.Pilot.CorpusTest do
  # The read-only snapshot must be the outer transaction to set isolation.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Observe.Extract.Pilot.{Corpus, Schema}
  alias Ixway.Repo

  test "an empty key cohort stays scoped and carries its sampling limits and schema" do
    keys = [Ecto.UUID.generate(), Ecto.UUID.generate()]

    corpus =
      Sandbox.unboxed_run(Repo, fn ->
        Corpus.export(key_ids: keys, pool: 50, turns: 3, sessions: 2)
      end)

    assert %{
             "format" => "ixway.extraction-pilot-corpus.v1",
             "items" => [],
             "sampling" => %{
               "key_ids" => ^keys,
               "pool_limit" => 50,
               "turn_candidates" => 0,
               "session_candidates" => 0
             }
           } = corpus

    assert corpus["sampling"]["turn_skipped"] == %{}
    assert corpus["sampling"]["session_skipped"] == %{}
    assert corpus["schema"] == Schema.default()
    assert {:ok, _, 0} = DateTime.from_iso8601(corpus["created_at"])
  end
end
