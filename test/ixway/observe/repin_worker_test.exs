defmodule Ixway.Observe.RepinWorkerTest do
  @moduledoc """
  The pass that keeps automatic re-derivation from dismantling the measured
  tier (ADR-0078).

  Re-derivation is replace-on-derive, so it deletes `count_tokens` pins while
  the memo that stops the component being measured again survives. That was an
  operator's problem while re-derivation was an operator's action; the
  counting pass now re-derives on its own, so this has to run on its own.
  """

  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Observe.{Enrich, RepinWorker, TokenAttribution}
  alias Ixway.TreeCorpus

  test "pins at most the requested number of measurements, then the default pass catches up" do
    assert :ok = RepinWorker.perform(%Oban.Job{args: %{}})
    TreeCorpus.seed_and_derive(store_content: true)

    [first, second | _] =
      Enrich.candidates()
      |> Enum.filter(&(&1.block_type == "tool_def"))
      |> Enum.uniq_by(& &1.hash)

    :ok = Enrich.record(first, {:ok, 17})
    :ok = Enrich.record(second, {:ok, 23})

    # A measured component must leave the paid counting queue even while it
    # still has unpinned estimates.
    remaining = MapSet.new(Enrich.candidates(), &{&1.hash, &1.tokenizer_family})
    refute {first.hash, first.tokenizer_family} in remaining
    refute {second.hash, second.tokenizer_family} in remaining
    assert pins() == []
    assert :ok = RepinWorker.perform(%Oban.Job{args: %{"limit" => 1}})
    assert length(pins()) == 1
    assert :ok = RepinWorker.perform(%Oban.Job{args: %{}})
    assert pins() == Enum.sort([{first.hash, 17}, {second.hash, 23}])
  end

  defp pins do
    from(a in TokenAttribution,
      where: is_nil(a.superseded_by) and a.method == "count_tokens",
      distinct: true,
      select: {a.block_hash, a.tokens}
    )
    |> Repo.all()
    |> Enum.sort()
  end
end
