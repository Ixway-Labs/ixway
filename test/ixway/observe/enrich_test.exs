defmodule Ixway.Observe.EnrichTest do
  @moduledoc """
  L2 enrichment: candidacy, isolated differencing, and the pin that must
  never move a span's sum.

  The renormalization assertions run against the corpus, because the trap is
  span-shaped: a pin changes the split *within* a request's budget, and only
  a span with several free blocks, thinking zeros and exact rows exercises
  the partition. Σ-per-request before equals Σ-per-request after, exactly —
  that is the whole contract, and everything downstream (session totals,
  waste, the audit) rests on it.
  """

  use Ixway.DataCase, async: true, group: :corpus

  import Ixway.Observe.Coerce, only: [to_integer: 1]

  alias Ixway.Observe.{ContentBlock, Derive, Enrich, TokenAttribution}
  alias Ixway.TreeCorpus

  describe "tokenizer_family/1" do
    test "splits on the tokenizer-family model names" do
      assert Enrich.tokenizer_family("claude-fable-5") == "new"
      assert Enrich.tokenizer_family("claude-mythos-5") == "new"
      assert Enrich.tokenizer_family("claude-sonnet-5") == "new"
      assert Enrich.tokenizer_family("claude-opus-4-8") == "new"
      assert Enrich.tokenizer_family("claude-opus-4-11") == "new"

      assert Enrich.tokenizer_family("claude-opus-4-5") == "old"
      assert Enrich.tokenizer_family("claude-haiku-4-5") == "old"
      assert Enrich.tokenizer_family(nil) == "old"
    end

    test "the 5 generation is one family — opus included" do
      # A model missing from the split is worse than an unknown one: it shares
      # a memo bucket with genuinely older tokenizers, so a count taken under
      # one gets pinned into the other's spans wearing `count_tokens`. That is
      # the `model_switch` error the module says is structurally impossible,
      # and the enumeration is the only thing making it so.
      assert Enrich.tokenizer_family("claude-opus-5") == "new"
      assert Enrich.tokenizer_family("claude-opus-5-20260101") == "new"

      # Same family, so a measurement taken under one is poolable with the
      # others — which is the whole point of keying the memo on the family.
      for model <- ~w(claude-opus-5 claude-sonnet-5 claude-fable-5) do
        assert Enrich.tokenizer_family(model) == Enrich.tokenizer_family("claude-fable-5")
      end
    end
  end

  describe "candidates/1" do
    test "offers only retained, unmeasured, estimated components — largest first" do
      TreeCorpus.seed_and_derive()

      # The corpus retains no content, so candidacy starts empty by design:
      # differencing needs bytes.
      assert Enrich.candidates() == []

      [first, second | _rest] = retain_tool_defs(2)

      candidates = Enrich.candidates()
      hashes = Enum.map(candidates, & &1.hash)
      assert first in hashes
      assert second in hashes

      estimates = Enum.map(candidates, & &1.estimated_tokens)
      assert estimates == Enum.sort(estimates, :desc)

      # A memo — even a failure memo — removes the candidate forever.
      [candidate | _rest] = candidates
      Enrich.record(candidate, {:error, :rejected})

      remaining = Enrich.candidates() |> Enum.map(& &1.hash)
      refute candidate.hash in remaining
    end
  end

  describe "measure/3" do
    test "differs the component against the anchor" do
      TreeCorpus.seed_and_derive()
      [hash | _rest] = retain_tool_defs(1)
      candidate = candidate_for(hash)

      Req.Test.stub(EnrichStub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        tokens = if body =~ "tools", do: 108, else: 8
        Req.Test.json(conn, %{"input_tokens" => tokens})
      end)

      assert {:ok, 100} = Enrich.measure(candidate, endpoint(), plug: {Req.Test, EnrichStub})
    end

    test "an anchor already in hand is not counted again" do
      # The anchor body states nothing but the model, so re-counting it per
      # candidate doubles a run's API spend for an answer that cannot have
      # changed. `measure/4` takes one already taken.
      TreeCorpus.seed_and_derive()
      [hash | _rest] = retain_tool_defs(1)
      candidate = candidate_for(hash)

      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(EnrichStub, fn conn ->
        Agent.update(counter, &(&1 + 1))
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        Req.Test.json(conn, %{"input_tokens" => if(body =~ "tools", do: 108, else: 8)})
      end)

      assert {:ok, 100} =
               Enrich.measure(candidate, endpoint(), [plug: {Req.Test, EnrichStub}], 8)

      assert Agent.get(counter, & &1) == 1, "the anchor was counted again"
    end

    test "a 400 is rejected, a 429 carries its retry-after" do
      TreeCorpus.seed_and_derive()
      [hash | _rest] = retain_tool_defs(1)
      candidate = candidate_for(hash)

      Req.Test.stub(EnrichStub, fn conn ->
        Plug.Conn.send_resp(conn, 400, ~s({"error":"bad"}))
      end)

      assert {:error, :rejected} =
               Enrich.measure(candidate, endpoint(), plug: {Req.Test, EnrichStub})

      Req.Test.stub(EnrichStub, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "7")
        |> Plug.Conn.send_resp(429, "")
      end)

      assert {:error, {:rate_limited, 7}} =
               Enrich.measure(candidate, endpoint(), plug: {Req.Test, EnrichStub})
    end
  end

  describe "pin/2" do
    test "renormalizes every affected span without moving its sum" do
      TreeCorpus.seed_and_derive()
      [hash | _rest] = retain_tool_defs(1)
      candidate = candidate_for(hash)

      before = span_sums()
      assert map_size(before) > 0

      %{pinned: pinned, skipped: _skipped} = Enrich.pin(candidate, 123)
      assert pinned > 0

      # Σ per request, live rows only: exactly unchanged, request by request.
      assert span_sums() == before

      pins =
        Repo.all(
          from a in TokenAttribution,
            where:
              a.block_hash == ^hash and a.method == "count_tokens" and
                is_nil(a.superseded_by)
        )

      assert pins != []
      assert Enum.all?(pins, &(&1.tokens == 123))

      # Non-destructive: the estimates survive, superseded by their pins.
      superseded =
        Repo.all(
          from a in TokenAttribution,
            where: a.block_hash == ^hash and not is_nil(a.superseded_by),
            select: a.method
        )

      assert "estimate" in superseded

      # Re-pinning finds no live estimate rows left for this block.
      assert %{pinned: 0} = Enrich.pin(candidate, 123)
    end

    test "an overshooting pin refuses rather than bending the sum" do
      TreeCorpus.seed_and_derive()
      [hash | _rest] = retain_tool_defs(1)
      candidate = candidate_for(hash)

      before = span_sums()

      %{pinned: 0, skipped: skipped} = Enrich.pin(candidate, 10_000_000)
      assert skipped > 0

      assert span_sums() == before

      assert Repo.aggregate(
               from(a in TokenAttribution, where: a.method == "count_tokens"),
               :count
             ) == 0
    end
  end

  describe "repin/1" do
    test "an unchanged re-derive preserves pins without a later re-pin pass" do
      TreeCorpus.seed_and_derive()
      [hash | _rest] = retain_tool_defs(1)
      candidate = candidate_for(hash)

      before = span_sums()

      %{pinned: pinned} = Enrich.pin(candidate, 123)
      assert pinned > 0
      Enrich.record(candidate, {:ok, 123})

      rederive_all()

      assert live_pins(hash) != []
      assert Enrich.candidates() == [], "the memo still suppresses re-measurement"

      assert Enrich.repin() == %{pinned: 0, skipped: 0}

      assert live_pins(hash) != []
      assert Enum.all?(live_pins(hash), &(&1 == 123))

      # The whole contract, again: restoring a pin may not move a span's sum.
      assert span_sums() == before
    end

    test "a failure memo is never pinned" do
      TreeCorpus.seed_and_derive()
      [hash | _rest] = retain_tool_defs(1)
      candidate = candidate_for(hash)

      before = span_sums()
      Enrich.record(candidate, {:error, :rejected})

      assert Enrich.repin() == %{pinned: 0, skipped: 0}
      assert live_pins(hash) == []
      assert span_sums() == before
    end
  end

  # The corpus stores no content; enrichment needs bytes. Backfill plausible
  # canonical JSON onto the largest tool_def blocks so they become candidates.
  defp retain_tool_defs(count) do
    hashes =
      Repo.all(
        from a in TokenAttribution,
          join: c in ContentBlock,
          on: c.hash == a.block_hash,
          where: is_nil(a.superseded_by) and a.method == "estimate",
          where: c.block_type == "tool_def",
          group_by: a.block_hash,
          order_by: [desc: sum(a.tokens)],
          limit: ^count,
          select: a.block_hash
      )

    for {hash, index} <- Enum.with_index(hashes) do
      Repo.update_all(
        from(c in ContentBlock, where: c.hash == ^hash),
        set: [
          content:
            Jason.encode!(%{
              "name" => "tool_#{index}",
              "input_schema" => %{"type" => "object"}
            }),
          content_omitted: false
        ]
      )

      hash
    end
  end

  defp candidate_for(hash) do
    Enum.find(Enrich.candidates(), &(&1.hash == hash)) ||
      flunk("block did not become a candidate")
  end

  defp endpoint do
    %{url: "https://upstream.test/v1/messages/count_tokens", headers: []}
  end

  defp live_pins(hash) do
    Repo.all(
      from a in TokenAttribution,
        where: a.block_hash == ^hash and a.method == "count_tokens",
        where: is_nil(a.superseded_by),
        select: a.tokens
    )
  end

  # What `mix ixway.reingest --stale` does to every stale row. Dispatch order,
  # so the prefix graph resolves the same edges it did the first time.
  defp rederive_all do
    Repo.all(
      from r in "gateway_requests",
        order_by: [asc: r.requested_at, asc: r.id],
        select: type(r.id, Ecto.UUID)
    )
    |> Enum.each(&(:ok = Derive.perform(%Oban.Job{args: %{"request_id" => &1}})))
  end

  defp span_sums do
    Repo.all(
      from a in TokenAttribution,
        where: is_nil(a.superseded_by) and a.direction == "input",
        group_by: a.gateway_request_id,
        select: {a.gateway_request_id, sum(a.tokens)}
    )
    |> Map.new(fn {id, sum} -> {id, to_integer(sum)} end)
  end
end
