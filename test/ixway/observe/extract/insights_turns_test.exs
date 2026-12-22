defmodule Ixway.Observe.Extract.InsightsTurnsTest do
  @moduledoc """
  `Insights.turns/1`, the `/turns` reader: one row per labeled turn under a
  shared `%Filter{}`, priced by the requests that served it, with the
  coverage line's two counts beside it.

  Async false: labeling resolves its backend from application config.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{Eligibility, Insights, TurnInsight, Worker, WorkProduct}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing
  alias Ixway.Query.Filter
  alias Ixway.TreeSnapshot

  alias IxwayWeb.Filters
  alias IxwayWeb.TurnLive.Index
  alias Plug.Conn.Query

  setup_all do
    %{content_snapshot: TreeSnapshot.build(store_content: true)}
  end

  setup %{content_snapshot: snapshot} do
    original = Application.get_env(:ixway, Extract)
    Application.put_env(:ixway, Extract, backend: ExtractStubBackend)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    session_id = TreeSnapshot.restore(snapshot)

    for turn_id <- Eligibility.eligible_turn_ids(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"turn_id" => turn_id})
            })

    # The corpus is pinned to a fixed date; the reader bounds by window, so
    # the ledger moves to two hours ago without reordering anything — inside
    # the week, clear of the hour.
    delta = DateTime.diff(DateTime.utc_now(), ~U[2026-08-03 20:00:00.000000Z], :second) - 7200

    Repo.update_all(
      from(r in "gateway_requests",
        update: [
          set: [requested_at: fragment("? + make_interval(secs => ?)", r.requested_at, ^delta)]
        ]
      ),
      []
    )

    %{session_id: session_id}
  end

  defp filter(query \\ "") do
    Filters.parse(Query.decode(query), Index.dims(), Index.filter_opts())
  end

  test "one row per labeled turn inside the window, priced by its serving requests", %{
    session_id: session_id
  } do
    rows = Insights.turns(filter())
    labeled = Repo.aggregate(Ixway.Observe.Extract.LabeledTurn, :count)

    assert length(rows) == labeled
    assert labeled > 1

    for row <- rows do
      assert row.session_id == session_id
      assert row.activity == "fix"
      assert row.domain == "software"
      assert "login" in row.keywords
      assert is_integer(row.seq)
      assert is_binary(row.summary)
      assert %DateTime{} = row.started_at
      assert is_integer(row.tokens)
      assert is_integer(row.products)
    end

    # The deterministic detectors anchor products to the turn's insight.
    assert Enum.any?(rows, &(&1.products > 0))

    # The corpus is unpriced throughout, so the cost is absent, never $0.
    assert Enum.all?(rows, &is_nil(&1.cost_usd))
    assert Enum.any?(rows, &(&1.unpriced > 0))
    assert Enum.any?(rows, &(&1.tokens > 0))

    # Outside the window: nothing, not a fallback to everything.
    assert Insights.turns(filter("window=hour")) == []
  end

  # Input is total input under either provider's accounting; Output beside
  # it. A serving request with no reported usage adds nothing to either, and
  # a turn none of whose serving requests reported stays unknown, not 0.
  test "a turn states Input and Output apart, summed over its serving requests" do
    anthropic = %{
      "input_tokens" => 12,
      "output_tokens" => 7,
      "cache_read_tokens" => 40_000,
      "cache_write_5m_tokens" => 3_000,
      "input_includes_cached" => false
    }

    inclusive = %{
      "input_tokens" => 900,
      "output_tokens" => 11,
      "cache_read_tokens" => 800,
      "input_includes_cached" => true
    }

    serving =
      Repo.all(
        from r in RequestRecord,
          where: not is_nil(r.serving_turn_id),
          order_by: [asc: r.requested_at, asc: r.id],
          select: {type(r.serving_turn_id, Ecto.UUID), r.id}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    labeled = MapSet.new(Insights.turns(filter()), & &1.turn_id)

    [{reported, reported_ids}, {silent, silent_ids} | _] =
      serving |> Enum.filter(fn {turn, _ids} -> turn in labeled end) |> Enum.sort()

    usages =
      reported_ids
      |> Enum.zip(Stream.cycle([anthropic, inclusive, nil]))
      |> Map.new()
      |> Map.put(hd(reported_ids), anthropic)

    for {id, usage} <- Map.merge(usages, Map.new(silent_ids, &{&1, nil})) do
      Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
        set: [usage: usage, total_input_tokens: Pricing.total_input(usage)]
      )
    end

    rows = Map.new(Insights.turns(filter()), &{&1.turn_id, &1})
    known = usages |> Map.values() |> Enum.reject(&is_nil/1)

    row = rows[reported]
    assert row.input_tokens == known |> Enum.map(&Pricing.total_input/1) |> Enum.sum()
    assert row.input_tokens >= 43_012
    assert row.output_tokens == known |> Enum.map(& &1["output_tokens"]) |> Enum.sum()
    assert row.tokens == row.input_tokens + row.output_tokens

    assert %{input_tokens: nil, output_tokens: nil, tokens: 0} = rows[silent]
  end

  test "the label dimensions narrow to the turn, not the session", %{session_id: session_id} do
    [first | _rest] = Insights.turns(filter())

    Repo.update_all(
      from(ti in TurnInsight, where: ti.id == type(^first.turn_insight_id, Ecto.UUID)),
      set: [activity: "implement", keywords: ["nowhere"]]
    )

    fix = Insights.turns(filter("activity=fix"))
    refute first.turn_id in Enum.map(fix, & &1.turn_id)
    assert fix != []

    assert Insights.turns(filter("activity=implement")) |> Enum.map(& &1.turn_id) == [
             first.turn_id
           ]

    assert Insights.turns(filter("keyword=nowhere")) |> Enum.map(& &1.turn_id) == [first.turn_id]

    assert Insights.turns(filter("keyword=~ogi")) |> Enum.map(& &1.turn_id) |> Enum.count() ==
             length(fix)

    assert Insights.turns(filter("not[keyword]=login")) |> Enum.map(& &1.turn_id) == [
             first.turn_id
           ]

    assert Insights.turns(filter("session=#{session_id}")) |> length() == length(fix) + 1
    assert Insights.turns(filter("session=#{Ecto.UUID.generate()}")) == []
  end

  test "a product's kind, a tool call and a repeated opening reach the turn that owns them" do
    rows = Insights.turns(filter())
    [first | _rest] = rows

    Repo.insert!(%WorkProduct{
      turn_insight_id: first.turn_insight_id,
      kind: "commit",
      title: "fix: the flaky login test",
      source: "deterministic"
    })

    assert first.turn_id in (Insights.turns(filter("kind=commit")) |> Enum.map(& &1.turn_id))
    assert Insights.turns(filter("kind=pull_request")) == []

    assert Enum.find(Insights.turns(filter()), &(&1.turn_id == first.turn_id)).products ==
             first.products + 1

    bash = Insights.turns(filter("tool=Bash"))
    assert bash != []
    assert length(bash) < length(rows)
    assert Insights.turns(filter("tool=NoSuchTool")) == []

    # The cancelled stream and its resend repeat one user block: two turns.
    [group] = Insights.recurrence_groups()
    hex = Base.encode16(group.text_sha256, case: :lower)
    repeated = Insights.turns(filter("recurrence=#{hex}"))
    assert Enum.sort(Enum.map(repeated, & &1.turn_id)) == group.turn_ids

    # No embedder, no generation, no cluster to name — an empty answer, not a raise.
    assert Insights.turns(filter("cluster=1")) == []
  end

  test "coverage counts every turn in the window beside the labeled ones" do
    %{turns: turns, labeled: labeled} = Insights.turn_coverage(filter())

    assert labeled == length(Insights.turns(filter()))
    assert turns >= labeled
    assert Insights.turn_coverage(filter("window=hour")) == %{turns: 0, labeled: 0}
  end

  test "the read is newest first and capped" do
    stamps = Insights.turns(filter()) |> Enum.map(& &1.started_at)
    assert stamps == Enum.sort(stamps, {:desc, DateTime})
    assert length(Insights.turns(filter(), limit: 2)) == 2
  end

  test "the filter's own clauses reach the query through the turns bindings" do
    assert Insights.turns(Filter.new(:turns)) != []
  end
end
