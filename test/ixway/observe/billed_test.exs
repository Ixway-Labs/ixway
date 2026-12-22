defmodule Ixway.Observe.BilledTest do
  @moduledoc """
  The billed view: provider usage, request by request, nothing re-balanced.

  Its conservation claim is different from the accretion tree's on purpose —
  the root is Σ(billed input + billed output) over the session's requests,
  replay included, which is exactly what the accretion tree must *not* sum.
  """

  use Ixway.DataCase, async: true, group: :corpus

  import Ixway.Observe.Coerce, only: [to_integer: 1]

  alias Ixway.Observe.Billed
  alias Ixway.Pricing
  alias Ixway.TreeCorpus

  test "summary normalizes cache-inclusive and cache-exclusive input and retains missing meters" do
    session_id = TreeCorpus.seed_and_derive()

    ids =
      Repo.all(
        from r in "gateway_requests",
          where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
          order_by: r.requested_at,
          limit: 3,
          select: type(r.id, Ecto.UUID)
      )

    [anthropic, openai, missing] = ids

    for {id, usage} <- [
          {anthropic,
           %{
             "input_tokens" => 20,
             "cache_read_tokens" => 70,
             "cache_write_5m_tokens" => 10,
             "output_tokens" => 5,
             "input_includes_cached" => false
           }},
          {openai,
           %{
             "input_tokens" => 100,
             "cache_read_tokens" => 70,
             "output_tokens" => 8,
             "input_includes_cached" => true
           }},
          {missing, %{}}
        ] do
      Repo.update_all(from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(id)),
        set: [usage: usage]
      )
    end

    summary = Billed.summary(session_id, request_ids: ids)
    assert summary.requests == 3
    assert summary.input == %{tokens: 200, reported: 2}
    assert summary.output == %{tokens: 13, reported: 2}
    assert summary.cache_read == %{tokens: 140, reported: 2}
    assert summary.fresh_input == %{tokens: 50, reported: 2}
    assert summary.cache_write == %{tokens: 10, reported: 1}
    assert summary.cache_read_share == %{read: 140, input: 200, reported: 2}
    assert summary.cost_usd == nil

    assert Billed.summary(session_id, request_ids: [missing]).cache_read == %{
             tokens: nil,
             reported: 0
           }

    Repo.update_all(from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(missing)),
      set: [usage: %{"cache_read_tokens" => 100}]
    )

    partial = Billed.summary(session_id, request_ids: ids)
    assert partial.cache_read == %{tokens: 240, reported: 3}
    assert partial.cache_read_share == summary.cache_read_share

    Repo.update_all(from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(missing)),
      set: [
        usage: %{"input_tokens" => 0, "output_tokens" => 0, "cache_read_tokens" => 0},
        unpriced: false,
        cost_usd: Decimal.new("0.125")
      ]
    )

    measured = Billed.summary(session_id, request_ids: [missing])
    assert measured.cache_read == %{tokens: 0, reported: 1}
    assert measured.input == %{tokens: 0, reported: 1}
    assert Decimal.equal?(measured.cost_usd, "0.125")
    assert Billed.summary(session_id, request_ids: []).input == %{tokens: nil, reported: 0}
  end

  test "the root is the session's billed tokens, and every node sums" do
    session_id = TreeCorpus.seed_and_derive()

    %{nodes: nodes, total_tokens: total, requests: requests} = Billed.tree(session_id)

    truth =
      Repo.all(
        from r in "gateway_requests",
          where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
          select: r.usage
      )
      |> Enum.map(fn usage ->
        to_integer(Pricing.total_input(usage)) + to_integer((usage || %{})["output_tokens"])
      end)
      |> Enum.sum()

    assert total == truth
    assert total > 0
    assert requests == 15

    root = Enum.find(nodes, &(&1.depth == 0))
    assert root.total_tokens == total

    by_parent = Enum.group_by(nodes, & &1.parent_id)

    for node <- nodes do
      children = Map.get(by_parent, node.id, [])
      child_total = children |> Enum.map(& &1.total_tokens) |> Enum.sum()
      assert node.total_tokens >= node.self_tokens + child_total - 1
      assert node.total_tokens == node.self_tokens + child_total
    end
  end

  test "components above the billed total widen the request, and the root with it" do
    session_id = TreeCorpus.seed_and_derive()

    request_id =
      Repo.one!(
        from r in "gateway_requests",
          where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
          order_by: [asc: r.requested_at, asc: r.id],
          limit: 1,
          select: type(r.id, Ecto.UUID)
      )

    # A provider reporting more thinking than output. `visible_output/2`
    # clamps the visible side at zero rather than going negative, so the
    # leaves sum *above* what was billed — and the request node already took
    # the wider of the two, because a parent narrower than its children is
    # not a tree. The root did not, so it stopped equalling its own children:
    # the one arithmetic this view exists to make visible.
    Repo.update_all(
      from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
      set: [
        usage: %{
          "input_tokens" => 10,
          "output_tokens" => 5,
          "reasoning_tokens" => 100,
          "input_includes_cached" => false
        }
      ]
    )

    %{nodes: nodes, total_tokens: total} = Billed.tree(session_id)

    root = Enum.find(nodes, &(&1.depth == 0))
    requests = Enum.filter(nodes, &(&1.depth == 1))

    widened = Enum.find(requests, &(&1.total_tokens == 110))
    assert widened, "the over-reported request did not take its components' width"

    assert root.total_tokens == requests |> Enum.map(& &1.total_tokens) |> Enum.sum()
    assert total == root.total_tokens
  end

  test "leaves are billing tiers, and a residual is labelled rather than re-balanced" do
    session_id = TreeCorpus.seed_and_derive()

    %{nodes: nodes} = Billed.tree(session_id)

    leaves = Enum.filter(nodes, &(&1.depth == 2))
    assert leaves != []

    tiers = [
      "Cache read",
      "Cache write, 5 minute",
      "Cache write, 1 hour",
      "Uncached input",
      "Output, reasoning",
      "Output, text"
    ]

    for leaf <- leaves do
      assert leaf.name in tiers
      assert leaf.method == "usage_exact"
      assert leaf.self_tokens > 0
    end

    # A request node carrying its own width is a billing gap and says so.
    for node <- Enum.filter(nodes, &(&1.depth == 1)), node.self_tokens > 0 do
      assert node.method == "residual"
    end
  end

  test "narrowing to request ids narrows the bill" do
    session_id = TreeCorpus.seed_and_derive()

    one_id =
      Repo.one!(
        from r in "gateway_requests",
          where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
          order_by: [asc: r.requested_at],
          limit: 1,
          select: type(r.id, Ecto.UUID)
      )

    whole = Billed.tree(session_id)
    narrowed = Billed.tree(session_id, request_ids: [one_id])

    assert narrowed.requests == 1
    assert narrowed.total_tokens < whole.total_tokens
  end
end
