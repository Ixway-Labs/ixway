defmodule Ixway.Observe.Extract.ServedProductsTest do
  @moduledoc """
  `Insights.served_products/1`: the turn each request was serving, and what
  that turn is recorded to have produced (ADR-0139).

  One rule places a request, the one `purpose_spend/1` already uses: the
  stored answer — the highest-`seq` boundary the request carried — wins, and
  the ephemeral inference (ADR-0074: run `i` served the turn run `i+1`
  closed) speaks only for a request the stored path could not place.
  """

  use Ixway.DataCase, async: true

  import Ixway.ServedTurnFixtures

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.{RequestRecord, Session}
  alias Ixway.Org.{Gate, SpendShare}
  alias Ixway.Query.Filter

  setup do
    now = DateTime.utc_now()

    session =
      Repo.insert!(%Session{
        id: Ecto.UUID.generate(),
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        request_count: 1
      })

    %{session: session.id, now: now}
  end

  test "no requests is an empty map, not a query" do
    assert Insights.served_products([]) == %{}
  end

  describe "the stored placement" do
    test "a request is placed on the highest-seq boundary it carried", ctx do
      request = request!(ctx, 30)
      _earlier = turn!(ctx.session, 1, [request])
      served = turn!(ctx.session, 3, [request])
      insight = label_turn!(served)
      product!(insight, served, "commit", "deterministic")

      assert %{^request => placement} = Insights.served_products([request])

      assert placement.tier == :stored
      assert placement.turn == served
      assert placement.labeled
      assert placement.products == [%{kind: "commit", source: "deterministic"}]
    end

    test "every request that carried the boundary is placed on the same turn", ctx do
      first = request!(ctx, 30)
      second = request!(ctx, 20)
      turn = turn!(ctx.session, 1, [first, second])
      insight = label_turn!(turn)
      product!(insight, turn, "test_run", "confirmed")

      served = Insights.served_products([first, second])

      assert served[first].turn == turn
      assert served[second].turn == turn
      assert served[second].products == [%{kind: "test_run", source: "confirmed"}]
    end

    test "a turn with no label is placed, and says it is unlabeled", ctx do
      request = request!(ctx, 30)
      turn = turn!(ctx.session, 1, [request])

      assert %{^request => %{tier: :stored, turn: ^turn, labeled: false, products: []}} =
               Insights.served_products([request])
    end

    test "a memo-hit turn reads its label but not another turn's products", ctx do
      # Two byte-identical turns share one insight (ADR-0033), and the
      # labeler records products against the turn it was labeling. The
      # second turn did not produce a second commit: it carries the label
      # and no product of its own.
      first = request!(ctx, 30)
      second = request!(ctx, 20)
      original = turn!(ctx.session, 1, [first])
      repeat = turn!(ctx.session, 3, [second])
      insight = label_turn!(original)
      label_turn!(repeat, insight)
      product!(insight, original, "commit", "deterministic")

      served = Insights.served_products([first, second])

      assert served[first].products == [%{kind: "commit", source: "deterministic"}]
      assert %{labeled: true, products: []} = served[second]
    end
  end

  describe "the ephemeral placement" do
    test "a run serves the turn its successor closed, with that label's products", ctx do
      serving = request!(ctx, 30)
      closing = request!(ctx, 20)
      insight = insight!("closed")
      anchor!(closing, insight)
      product!(insight, nil, "deployment", "deterministic")

      served = Insights.served_products([serving, closing])

      assert %{tier: :ephemeral, turn: ^insight, labeled: true} = served[serving]
      assert served[serving].products == [%{kind: "deployment", source: "deterministic"}]

      # The closing request's own run is the session's last: it serves the
      # still-open turn, which no label names yet.
      refute Map.has_key?(served, closing)
    end

    test "only the requests asked about are returned, though their neighbours place them", ctx do
      serving = request!(ctx, 30)
      closing = request!(ctx, 20)
      anchor!(closing, insight!("closed"))

      assert Map.keys(Insights.served_products([serving])) == [serving]
    end
  end

  test "the stored placement wins over the ephemeral inference", ctx do
    request = request!(ctx, 30)
    closing = request!(ctx, 20)
    anchor!(closing, insight!("ephemeral"))
    turn = turn!(ctx.session, 1, [request])
    label_turn!(turn)

    assert %{^request => %{tier: :stored, turn: ^turn}} = Insights.served_products([request])
  end

  test "a request no rule places is absent rather than guessed", ctx do
    request = request!(ctx, 30)

    assert Insights.served_products([request]) == %{}
  end

  test "SQL spend trends agree with stored, ephemeral and excluded purpose placement", ctx do
    serving = request!(ctx, 40)
    closing = request!(ctx, 30)
    anchor!(closing, insight!("ephemeral"))
    stored = request!(ctx, 20)
    turn = turn!(ctx.session, 1, [stored])
    label_turn!(turn)
    overhead = request!(ctx, 10)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^overhead),
      set: [request_class: "utility"]
    )

    Repo.update_all(RequestRecord, set: [cost_usd: Decimal.new("0.10"), unpriced: false])
    filter = Filter.new(:requests)
    expected = SpendShare.read(filter, :work, %Gate{})
    actual = SpendShare.trend(filter, :work, %Gate{})
    assert Enum.any?(expected, &(&1.label == "overhead"))
    assert {"implement", _} = Insights.purpose_placer().(%{id: serving, request_class: "main"})

    assert Enum.map(actual.series, &{&1.label, &1.requests, &1.value}) ==
             Enum.map(expected, &{&1.label, &1.requests, &1.value})
  end

  defp request!(%{session: session, now: now}, seconds_ago) do
    at = DateTime.add(now, -seconds_ago, :second)
    unique = System.unique_integer([:positive])

    Repo.insert!(%RequestRecord{
      derived_session_id: session,
      status: "ok",
      http_status: 200,
      requested_model: "served-model",
      resolved_model: "served-model",
      backend_id: "alpha",
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      request_class: "main",
      requested_at: at,
      completed_at: at,
      usage: %{"input_tokens" => 100, "output_tokens" => 10},
      idempotency_key: :crypto.hash(:sha256, "served-#{unique}"),
      chain_id: "served-chain",
      chain_seq: unique,
      row_hash: :crypto.hash(:sha256, "served-row-#{unique}"),
      hash_version: 1,
      inserted_at: at
    }).id
  end
end
