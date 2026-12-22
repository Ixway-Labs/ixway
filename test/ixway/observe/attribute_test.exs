defmodule Ixway.Observe.AttributeTest do
  @moduledoc """
  Token attribution over the real corpus.

  Two invariants, and they are different in kind.

  **Per-span, exact by construction.** For every request, the attributions sum
  to exactly its budget. This is the one that catches real bugs, and
  `Ixway.Observe.Apportion` guarantees it arithmetically.

  **Global, true by definition.** `billed = attributable + replay_cost`. The
  gap is not a shortfall — it is what the session paid to re-send context it
  had already sent, and on this corpus it is 83.4 % of all input spend. The
  assertion here exists mostly to stop someone "fixing" it: budgeting spans at
  `total_input` makes the naive identity hold and reintroduces the O(n²) double
  count attribution exists to eliminate.
  """

  # In the :corpus group: these modules all seed the same content-addressed
  # corpus, so concurrent runs contend on identical unique keys (content_blocks
  # hashes, agent identities, the corpus session row) and deadlock. The group
  # serializes them against each other while they stay concurrent with the
  # rest of the async suite.
  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.GatewayFixtures

  alias Ixway.Observe.{
    Attribute,
    Blocks,
    Classify,
    Composition,
    ContentBlock,
    Derive,
    Replay,
    TokenAttribution
  }

  alias Ixway.Observe.Blocks.Store
  alias Ixway.Pricing
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  describe "the per-span invariant" do
    test "every attributed request's rows sum to exactly its budget" do
      ids = seed()
      derive_all(ids)

      spans =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.attributed_at) and not is_nil(r.attribution_budget),
            select: %{id: type(r.id, Ecto.UUID), budget: r.attribution_budget}
        )

      assert spans != []

      # The invariant is per (request, DIRECTION): input rows sum to the prefix
      # budget, output rows to what was billed for output. Summing the two
      # together would compare a prompt budget against a prompt-plus-response
      # total and look broken while being right.
      for span <- spans do
        attributed =
          Repo.one(
            from a in TokenAttribution,
              where: a.gateway_request_id == ^span.id and is_nil(a.superseded_by),
              where: a.direction == "input",
              select: coalesce(sum(a.tokens), 0)
          )

        assert attributed == span.budget,
               "span #{span.id} budgeted #{span.budget} but attributed #{attributed}"
      end
    end

    test "a chained request is budgeted at its delta, not its prompt" do
      # The single most important number in the stage. Exchange 15 re-sends a
      # 107,538-token prompt; only 2,361 of it is new, and only that is
      # attributed here — the rest was attributed on an ancestor.
      ids = seed()
      derive_all(ids)

      row = span_for(ids[15])

      assert row.attribution_basis == "delta"
      assert row.attribution_budget == 2361
      assert row.total_input_tokens == 107_538
    end

    test "an unchained request is budgeted at its whole prompt" do
      ids = seed()
      derive_all(ids)

      row = span_for(ids[3])

      assert row.attribution_basis == "full"
      assert row.attribution_budget == row.total_input_tokens
    end

    test "a request with no usage is attributed nothing, not zero" do
      # Absence stays distinguishable from a measured nothing. A zero
      # row would sum into every aggregate as a confident measurement.
      # Exchange 1 is the recorded 429; synthetic 103 is a count_tokens call,
      # which the 2.1.332 corpus does not contain.
      ids = seed(SessionFixture.load(@session) ++ [count_tokens_exchange()])
      derive_all(ids)

      for seq <- [1, 103] do
        assert Repo.aggregate(
                 from(a in TokenAttribution, where: a.gateway_request_id == ^ids[seq]),
                 :count
               ) == 0
      end
    end
  end

  describe "the global identity" do
    test "billed equals attributable plus replay cost" do
      ids = seed()
      derive_all(ids)

      # Postgres sums bigints into a numeric, which Ecto loads as a Decimal.
      billed =
        to_integer(Repo.one(from r in "gateway_requests", select: sum(r.total_input_tokens)))

      # Input only. `billed` is `total_input_tokens`, so folding output rows in
      # would subtract response tokens from a prompt total — an identity that
      # stayed accidentally true only while the corpus produced no output rows.
      attributable =
        to_integer(
          Repo.one(
            from a in TokenAttribution, where: a.direction == "input", select: sum(a.tokens)
          )
        )

      replay = billed - attributable

      assert billed == 1_166_777
      assert attributable == 193_707
      assert replay == 973_070

      # Independently: replay cost is what the spans declined to claim, summed
      # per span rather than derived from the total above. Two different routes
      # to the same number is what makes this an identity rather than a
      # restatement of the subtraction that produced it.
      declined =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.attributed_at),
            select: {r.total_input_tokens, r.attribution_budget}
        )
        |> Enum.map(fn {total, claimed} -> (total || 0) - (claimed || 0) end)
        |> Enum.sum()

      unattributed =
        to_integer(
          Repo.one(
            from r in "gateway_requests",
              where: is_nil(r.attributed_at),
              select: sum(r.total_input_tokens)
          )
        )

      assert declined + unattributed == replay

      # The gap is the product, not a defect. If this ratio ever collapses
      # toward zero someone has budgeted spans at total_input, which restores
      # the naive identity and reintroduces the O(n^2) double count.
      assert replay / billed > 0.5,
             "replay cost collapsed to #{Float.round(replay / billed * 100, 1)}% — " <>
               "check that chained spans are still budgeted at prefix_delta"
    end

    test "basis is recorded on every row, so the units are never mixed silently" do
      ids = seed()
      derive_all(ids)

      bases = Repo.all(from a in TokenAttribution, distinct: true, select: a.basis)
      assert Enum.sort(bases) == ["delta", "full", "repeat"]
    end

    test "the repeat rule keeps utility one-shots from claiming their whole persona" do
      # The motivating pathology: harness one-shots re-send a large fixed
      # persona around a small sliding window and never prefix-chain, so
      # charged as ordinary roots they claim it in full every time — 26 monitor
      # calls claiming 920k tokens for 36k of unique content.
      #
      # The 2.1.332 corpus contains no utility one-shots (2.1.220 sent three),
      # so this seeds three synthetic ones: the same persona around a different
      # sliding window each time.
      ids = seed(synthetic_one_shots())
      derive_all(ids)

      repeats =
        Repo.all(
          from a in TokenAttribution,
            where: a.basis == "repeat" and a.method == "repeat",
            select: a.tokens
        )

      assert repeats != [], "the repeat rule never fired on a corpus that contains utility calls"
      assert Enum.all?(repeats, &(&1 == 0)), "a repeated block must be attributed exactly zero"

      # Utility spans claim strictly less than their prompt, and the shortfall
      # is the persona they had already sent.
      spans =
        Repo.all(
          from r in "gateway_requests",
            where: r.attribution_basis == "repeat",
            select: {r.total_input_tokens, r.attribution_budget}
        )

      assert length(spans) == 3

      assert Enum.any?(spans, fn {total, claimed} -> claimed < total end),
             "every repeat span claimed its whole prompt, so the rule is inert"
    end
  end

  describe "method" do
    test "thinking blocks are attributed exactly zero, measured not estimated" do
      # Replayed prior-turn thinking is stripped upstream. Estimating it from
      # visible text would price a real cost at zero for a client using
      # omitted thinking, and a zero cost at hundreds for one that is not.
      ids = seed()
      derive_all(ids)

      thinking =
        Repo.all(
          from a in TokenAttribution,
            join: c in ContentBlock,
            on: c.hash == a.block_hash,
            where: c.block_type in ["thinking", "redacted_thinking"],
            select: {a.tokens, a.method}
        )

      assert thinking != []

      assert Enum.all?(thinking, fn {tokens, method} ->
               tokens == 0 and method == "usage_exact"
             end)
    end

    test "a multi-block split is labelled an estimate" do
      ids = seed()
      derive_all(ids)

      methods = Repo.all(from a in TokenAttribution, distinct: true, select: a.method)
      assert "estimate" in methods
    end
  end

  describe "the apportionment weight" do
    test "attribution deltas conserve first, repeated, changed and removed shares" do
      {request, _hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          blocks: [%{type: "text", char_len: 600}, %{type: "text", char_len: 300}]
        )

      assert {{:ok, 2, _}, 900} = attribute_delta(request)
      assert {{:ok, 2, _}, 0} = attribute_delta(request)
      assert {{:ok, 2, _}, 100} = attribute_delta(%{request | prefix_delta: 1000})

      empty =
        request
        |> Map.put(:prefix_delta, nil)
        |> Map.put(:prefix_parent_id, nil)
        |> Map.put(:total_input_tokens, 0)

      assert {{:skip, []}, -1000} = attribute_delta(empty)
      assert zone_rows(request.id) == []
      assert {{:skip, []}, 0} = attribute_delta(empty)
    end

    test "only replacement of existing shares reads their live total" do
      {request, _} =
        zone_request(delta: 60, input_tokens: 20, blocks: [%{type: "text", char_len: 30}])

      handler = make_ref()
      :ok = :telemetry.attach(handler, [:ixway, :repo, :query], &__MODULE__.note_total/4, self())

      try do
        assert {{:ok, 1, _}, 60} = attribute_delta(request)
        refute_received :read_total
        assert {{:ok, 1, _}, 0} = attribute_delta(request)
        refute_received :read_total
        assert {{:ok, 1, _}, 12} = attribute_delta(%{request | prefix_delta: 72})
        assert_received :read_total
      after
        :telemetry.detach(handler)
      end
    end

    test "an unchanged calculation preserves supersession pins and returns zero delta" do
      {request, _hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          blocks: [%{type: "text", char_len: 600}, %{type: "text", char_len: 300}]
        )

      assert {{:ok, 2, _}, 900} = attribute_delta(request)
      original = hd(zone_rows(request.id))

      pin =
        original
        |> Map.from_struct()
        |> Map.drop([:__meta__])
        |> Map.merge(%{id: Ecto.UUID.generate(), method: "count_tokens"})

      Repo.insert_all(TokenAttribution, [pin])

      Repo.update_all(from(a in TokenAttribution, where: a.id == ^original.id),
        set: [superseded_by: pin.id]
      )

      before = Repo.all(from(a in TokenAttribution, where: a.gateway_request_id == ^request.id))
      assert {{:ok, 2, _}, 0} = attribute_delta(request)

      assert Repo.all(from(a in TokenAttribution, where: a.gateway_request_id == ^request.id)) ==
               before

      assert {{:ok, 2, _}, 100} = attribute_delta(%{request | prefix_delta: 1000})
    end

    test "an unchanged attribution keeps identities; a changed budget replaces them" do
      {request, _hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          blocks: [%{type: "text", char_len: 600}, %{type: "text", char_len: 300}]
        )

      assert {:ok, 2, _columns} = Attribute.attribute(request)
      before = zone_rows(request.id)
      assert {:ok, 2, _columns} = Attribute.attribute(request)
      assert zone_rows(request.id) == before
      assert {:ok, 2, _columns} = Attribute.attribute(%{request | prefix_delta: 1000})
      after_rows = zone_rows(request.id)
      assert Enum.sum(Enum.map(after_rows, & &1.tokens)) == 1000
      refute MapSet.new(Enum.map(after_rows, & &1.id)) == MapSet.new(Enum.map(before, & &1.id))
    end

    test "a dense block outweighs prose of the same length" do
      # Equal characters, different classes. Weighting by raw length said they
      # cost the same; `TokenEstimate` is calibrated on real Claude Code
      # traffic, where JSON-shaped blocks tokenize at 2.4 chars/token against
      # prose at 3.0 — so the tool_result is worth 25% more per character.
      {request, hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          blocks: [
            %{type: "tool_result", char_len: 600},
            %{type: "text", char_len: 600}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      [json, prose] = zone_rows_by_hash(request.id, hashes)

      assert json.tokens > prose.tokens
      # 600/2.4 = 250 against 600/3.0 = 200, over a 900-token span.
      assert json.tokens == 500
      assert prose.tokens == 400
      assert json.tokens + prose.tokens == 900
    end

    test "an image is weighed at what its patches cost, not at its base64 length" do
      # An image's `char_len` is its encoded payload — 252k characters on
      # average against a text block's 1.5k. Weighted by length, an image whose
      # dimensions were never sniffed (so `image_pins/5` cannot pin it) took
      # nearly the whole span while being worth about 1,600 tokens.
      {request, hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          blocks: [
            %{type: "image", char_len: 250_000},
            %{type: "text", char_len: 1_500}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      [image, text] = zone_rows_by_hash(request.id, hashes)

      # By length the image would have taken 99.4% of the span. By the
      # fallback image budget (1,600) against 1,500/3.0 = 500, it takes 76%.
      assert image.tokens == 686
      assert text.tokens == 214
      assert image.tokens + text.tokens == 900
    end
  end

  @doc false
  def note_total(_, _, %{source: "token_attributions", query: sql}, pid) when pid == self() do
    if String.contains?(sql, "sum("), do: send(pid, :read_total)
  end

  def note_total(_, _, _, _), do: :ok

  defp attribute_delta(request) do
    {:ok, result} =
      Repo.transaction(fn ->
        :ok = Attribute.lock_request(request.id)
        Attribute.attribute_with_delta(request)
      end)

    result
  end

  describe "the local tokenizer's weight" do
    test "a counted span splits by its counts and says which method it used" do
      # Same characters, very different real token counts — the case a
      # chars-per-token average cannot see. 900 tokens over weights 300 and
      # 100 is 675/225; by character length it would have been 450/450.
      {request, hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          blocks: [
            %{type: "text", char_len: 600, token_len: 300},
            %{type: "text", char_len: 600, token_len: 100}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      [dense, sparse] = zone_rows_by_hash(request.id, hashes)

      assert dense.tokens == 675
      assert sparse.tokens == 225
      assert dense.tokens + sparse.tokens == 900

      # The label is the point: locally counted, and deliberately not exact.
      assert dense.method == "local_tokenizer"
      assert sparse.method == "local_tokenizer"
      refute "local_tokenizer" in Composition.exact_methods()
    end

    test "a span only half counted stays an estimate" do
      # Weighing one block by a tokenizer and its neighbour by an average
      # produces a ratio neither method would have produced. The honest label
      # for a mixed span is the weaker of the two.
      {request, hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          blocks: [
            %{type: "text", char_len: 600, token_len: 300},
            %{type: "text", char_len: 600}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      assert Enum.all?(zone_rows_by_hash(request.id, hashes), &(&1.method == "estimate"))
    end

    test "a zero count is a count, not a missing one" do
      {request, hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          blocks: [
            %{type: "text", char_len: 600, token_len: 300},
            %{type: "text", char_len: 4, token_len: 0}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      [full, empty] = zone_rows_by_hash(request.id, hashes)

      assert full.tokens == 900
      assert empty.tokens == 0
      assert full.method == "local_tokenizer"
    end
  end

  describe "the cache-zone partition" do
    test "a lone write-segment block is pinned exactly; the fresh tail takes its own truth" do
      # Chained span, parent fully cache-served (write + fresh == delta), one
      # TTL, breakpoint on the first suffix block: the segment is that block
      # alone and its size is the provider's cache_write count, exactly. The
      # fresh pool's total is input_tokens, exactly — and being a two-block
      # pool, its split stays an estimate.
      {request, hashes} =
        zone_request(
          delta: 700,
          input_tokens: 200,
          cache_write_5m_tokens: 500,
          blocks: [
            {"5m", 100},
            {nil, 300},
            {nil, 100}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      rows = zone_rows_by_hash(request.id, hashes)

      assert rows == [
               %{tokens: 500, method: "cache_zone_exact"},
               %{tokens: 150, method: "estimate"},
               %{tokens: 50, method: "estimate"}
             ]
    end

    test "a multi-block segment stays an estimate inside an exactly-sized pool" do
      {request, hashes} =
        zone_request(
          delta: 700,
          input_tokens: 200,
          cache_write_1h_tokens: 500,
          blocks: [
            {nil, 100},
            {"1h", 300},
            {nil, 150}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      rows = zone_rows_by_hash(request.id, hashes)

      # Segment [0..1] shares exactly 500 by char length; the lone fresh
      # block takes input_tokens exactly.
      assert rows == [
               %{tokens: 125, method: "estimate"},
               %{tokens: 375, method: "estimate"},
               %{tokens: 200, method: "cache_zone_exact"}
             ]
    end

    test "arithmetic that does not close refuses the partition" do
      # write + fresh != delta means the parent was not fully cache-served,
      # and any boundary would be an estimate wearing an exact label — the
      # known-fragile case, deliberately not supported.
      {request, hashes} =
        zone_request(
          delta: 900,
          input_tokens: 200,
          cache_write_5m_tokens: 500,
          blocks: [
            {"5m", 100},
            {nil, 300},
            {nil, 100}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      rows = zone_rows_by_hash(request.id, hashes)

      assert Enum.all?(rows, &(&1.method == "estimate"))
      assert rows |> Enum.map(& &1.tokens) |> Enum.sum() == 900
    end
  end

  describe "the image formula" do
    test "a sniffed image is pinned at its patch count; the rest keeps the remainder" do
      # 280×280 → ⌈280/28⌉² = 100 patches, exact from settlement-sniffed
      # dimensions. The remaining budget belongs to the lone text block —
      # exact too, since it is a single block over an exactly-known
      # remainder.
      {request, hashes} =
        zone_request(
          delta: 300,
          input_tokens: 0,
          blocks: [
            %{type: "image", char_len: 5_000, w: 280, h: 280},
            {nil, 400}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      assert zone_rows_by_hash(request.id, hashes) == [
               %{tokens: 100, method: "image_formula"},
               %{tokens: 200, method: "delta_exact"}
             ]
    end

    test "pins that would overspend the budget revert whole" do
      # A formula pin above the span's budget is arithmetic disproving its
      # own inputs — the honest outcome is the estimate, not a bent Σ.
      {request, hashes} =
        zone_request(
          delta: 50,
          input_tokens: 0,
          blocks: [
            %{type: "image", char_len: 5_000, w: 280, h: 280},
            {nil, 5_000}
          ]
        )

      assert {:ok, _count, _columns} = Attribute.attribute(request)

      rows = zone_rows_by_hash(request.id, hashes)
      assert Enum.all?(rows, &(&1.method == "estimate"))
      assert rows |> Enum.map(& &1.tokens) |> Enum.sum() == 50
    end
  end

  # A chained request crafted for the zone partition: `blocks` is
  # `{ttl | nil, char_len}` per free block — or a map with `:type`, `:w`,
  # `:h` for image blocks — hashes minted fresh so the rows satisfy their
  # FKs.
  defp zone_request(opts) do
    key = GatewayFixtures.stored_key!(%{name: "zone-#{System.unique_integer([:positive])}"})
    id = Ecto.UUID.generate()
    delta = Keyword.fetch!(opts, :delta)

    blocks =
      for {spec, index} <- Enum.with_index(Keyword.fetch!(opts, :blocks)) do
        {ttl, char_len, type, image_w, image_h} =
          case spec do
            {ttl, char_len} -> {ttl, char_len, "text", nil, nil}
            %{} = block -> {block[:ttl], block.char_len, block.type, block[:w], block[:h]}
          end

        token_len = is_map(spec) && spec[:token_len]

        hash = :crypto.hash(:sha256, "zone-#{id}-#{index}")

        %{
          hash: hash,
          block_type: type,
          prefix_visible: true,
          char_len: char_len,
          token_len: token_len || nil,
          cache_control: ttl && %{"type" => "ephemeral", "ttl" => ttl},
          image_w: image_w,
          image_h: image_h
        }
      end

    Repo.insert_all(
      ContentBlock,
      for block <- blocks do
        %{
          hash: block.hash,
          block_hash_version: 1,
          block_type: block.block_type,
          section: "messages",
          char_len: block.char_len,
          byte_len: block.char_len,
          token_len: block.token_len,
          tokenizer: block.token_len && "test-v1",
          content_omitted: true,
          image_w: block.image_w,
          image_h: block.image_h,
          first_seen_at: DateTime.utc_now()
        }
      end
    )

    write_5m = Keyword.get(opts, :cache_write_5m_tokens, 0)
    write_1h = Keyword.get(opts, :cache_write_1h_tokens, 0)
    input = Keyword.fetch!(opts, :input_tokens)
    read = 10_000

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "zone-corpus",
        session_source: "client_header",
        resolved_model: "m",
        status: "ok",
        requested_at: ~U[2026-08-03 20:00:00.000000Z],
        total_input_tokens: read + write_5m + write_1h + input,
        usage: %{"input_tokens" => input, "output_tokens" => 1},
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "zone-#{id}"),
        chain_id: "zone-test",
        chain_seq: System.unique_integer([:positive]),
        row_hash: :crypto.hash(:sha256, "zone-row-#{id}"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      }
    ])

    request = %{
      id: id,
      derived_agent_id: nil,
      prefix_parent_id: nil,
      prefix_delta: delta,
      total_input_tokens: read + write_5m + write_1h + input,
      input_tokens: input,
      cache_read_tokens: read,
      cache_write_5m_tokens: write_5m,
      cache_write_1h_tokens: write_1h,
      output_tokens: nil,
      reasoning_tokens: nil,
      request_class: "main",
      virtual_key_id: key.id,
      requested_at: DateTime.utc_now(),
      blocks: blocks,
      response_blocks: []
    }

    {request, Enum.map(blocks, & &1.hash)}
  end

  defp zone_rows(request_id) do
    Repo.all(
      from a in TokenAttribution, where: a.gateway_request_id == ^request_id, order_by: a.id
    )
  end

  defp zone_rows_by_hash(request_id, hashes) do
    rows =
      Repo.all(
        from a in TokenAttribution,
          where: a.gateway_request_id == ^request_id and a.direction == "input",
          select: %{hash: a.block_hash, tokens: a.tokens, method: a.method}
      )
      |> Map.new(fn row -> {row.hash, %{tokens: row.tokens, method: row.method}} end)

    Enum.map(hashes, &Map.fetch!(rows, &1))
  end

  describe "the output side" do
    test "apportions output_tokens across response blocks, thinking exactly" do
      # Thinking takes reasoning_tokens from output_tokens_details, which is
      # billing truth. Estimating it from visible text would price it at zero
      # for a client using omitted thinking — which this corpus does.
      id = seed_with_response()
      derive(id)

      rows =
        Repo.all(
          from a in TokenAttribution,
            join: c in ContentBlock,
            on: c.hash == a.block_hash,
            where: a.gateway_request_id == ^id and a.direction == "output",
            select: %{tokens: a.tokens, method: a.method, type: c.block_type}
        )

      assert rows != [], "expected output attribution over the response blocks"
      assert Enum.sum(Enum.map(rows, & &1.tokens)) == 500

      thinking = Enum.filter(rows, &(&1.type == "thinking"))
      assert Enum.sum(Enum.map(thinking, & &1.tokens)) == 40
      assert Enum.all?(thinking, &(&1.method == "usage_exact"))
    end

    test "a response whose only block is thinking still spends its whole budget" do
      # The budget used to be split as `reasoning` to thinking and the
      # remainder to visible blocks, unconditionally. With no visible blocks
      # the remainder was apportioned across an empty list and vanished —
      # observed live on Ollama, where 40 billed output tokens attributed to
      # nothing on a row that still claimed `usage_exact`.
      id = seed_thinking_only_response()
      derive(id)

      rows =
        Repo.all(
          from a in TokenAttribution,
            where: a.gateway_request_id == ^id and a.direction == "output",
            select: a.tokens
        )

      assert rows != []
      assert Enum.sum(rows) == 40, "output attribution must sum to the billed output tokens"
    end

    test "an unreported thinking split is estimated, never invented" do
      # `reasoning_tokens: nil` means the provider stated no split. The old
      # `nil || 0` minted a `usage_exact` zero for the thinking block — a
      # measurement nobody took. With no truth to pin, the whole budget
      # apportions across every block by character length, and every row
      # says `estimate`.
      id = seed_with_response(%{}, String.duplicate("t", 300))
      derive(id)

      rows =
        Repo.all(
          from a in TokenAttribution,
            join: c in ContentBlock,
            on: c.hash == a.block_hash,
            where: a.gateway_request_id == ^id and a.direction == "output",
            select: %{tokens: a.tokens, method: a.method, type: c.block_type}
        )

      assert rows != []
      assert Enum.sum(Enum.map(rows, & &1.tokens)) == 500
      assert Enum.all?(rows, &(&1.method == "estimate"))

      thinking = Enum.filter(rows, &(&1.type == "thinking"))
      assert Enum.sum(Enum.map(thinking, & &1.tokens)) > 0
    end

    test "a provider-reported zero split stays exact" do
      # Observed on real fable-5 traffic: the final message_delta reports
      # `thinking_tokens: 0` beside a streamed thinking block. That zero is
      # billing truth (ADR-0006), so the thinking row keeps it at
      # `usage_exact` and the visible side takes the whole budget.
      id = seed_with_response(%{"reasoning_tokens" => 0}, String.duplicate("t", 300))
      derive(id)

      rows =
        Repo.all(
          from a in TokenAttribution,
            join: c in ContentBlock,
            on: c.hash == a.block_hash,
            where: a.gateway_request_id == ^id and a.direction == "output",
            select: %{tokens: a.tokens, method: a.method, type: c.block_type}
        )

      assert Enum.sum(Enum.map(rows, & &1.tokens)) == 500

      thinking = Enum.filter(rows, &(&1.type == "thinking"))
      assert Enum.map(thinking, & &1.tokens) == [0]
      assert Enum.map(thinking, & &1.method) == ["usage_exact"]
    end

    test "output rows never inherit the input span's basis" do
      # Output is budgeted at output_tokens and never at a prefix delta, so an
      # output row labelled `delta` claims a budget it did not receive. That is
      # exactly the mixed-units ambiguity the basis rule forbids.
      id = seed_with_response()
      derive(id)

      bases =
        Repo.all(
          from a in TokenAttribution,
            where: a.gateway_request_id == ^id and a.direction == "output",
            distinct: true,
            select: a.basis
        )

      assert bases == ["full"]
    end

    test "a request with no captured response has no output rows, and that is honest" do
      # output_tokens is still billed, still recorded and still in every spend
      # total. What is missing is the breakdown, not the money.
      ids = seed()
      derive_all(ids)

      output = Repo.aggregate(from(a in TokenAttribution, where: a.direction == "output"), :count)
      assert output == 0

      billed_output =
        Repo.one(
          from r in "gateway_requests",
            select: sum(fragment("(?->>'output_tokens')::bigint", r.usage))
        )

      assert to_integer(billed_output) > 0
    end
  end

  describe "idempotence" do
    test "re-deriving replaces attribution rather than duplicating it" do
      ids = seed()
      derive_all(ids)

      before = Repo.aggregate(TokenAttribution, :count)
      sum_before = Repo.one(from a in TokenAttribution, select: sum(a.tokens))

      derive_all(ids)

      assert Repo.aggregate(TokenAttribution, :count) == before
      assert Repo.one(from a in TokenAttribution, select: sum(a.tokens)) == sum_before
    end
  end

  # One request with a real captured response, so the output path has blocks.
  defp seed_with_response, do: seed_with_response(%{"reasoning_tokens" => 40}, "")

  defp seed_with_response(usage_overrides, thinking_text) do
    key = GatewayFixtures.stored_key!(%{name: "out-#{System.unique_integer([:positive])}"})
    id = Ecto.UUID.generate()

    body = %{"model" => "m", "messages" => [%{"role" => "user", "content" => "hi"}]}
    blocks = Blocks.walk(body)

    response =
      Jason.encode!(%{
        "id" => "msg_out",
        "model" => "m",
        "role" => "assistant",
        "stop_reason" => "end_turn",
        "content" => [
          %{"type" => "thinking", "thinking" => thinking_text, "signature" => "sig"},
          %{"type" => "text", "text" => String.duplicate("a", 400)},
          %{"type" => "text", "text" => String.duplicate("b", 200)}
        ],
        "usage" => %{
          "input_tokens" => 100,
          "output_tokens" => 500
        }
      })

    usage =
      Map.merge(
        %{"input_tokens" => 100, "output_tokens" => 500, "input_includes_cached" => false},
        usage_overrides
      )

    Repo.insert_all("gateway_requests", [
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "output-corpus",
        session_source: "client_header",
        resolved_model: "m",
        status: "ok",
        requested_at: ~U[2026-08-03 20:00:00.000000Z],
        total_input_tokens: Pricing.total_input(usage),
        usage: usage,
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "out"),
        chain_id: "out-test",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "out-row"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      })
    ])

    Store.put(id, blocks, false, :input)

    {:ok, replayed} = Replay.response(response, :anthropic, stream: false)
    Store.put(id, Blocks.walk_response(replayed.blocks), false, :output)

    Repo.insert_all("raw_captures", [
      %{
        id: Ecto.UUID.bingenerate(),
        gateway_request_id: Ecto.UUID.dump!(id),
        method: "POST",
        path: "/v1/messages",
        request_body: Jason.encode!(body),
        response_body: response,
        chunk_timings: [],
        inserted_at: DateTime.utc_now()
      }
    ])

    id
  end

  # A local engine can answer with a lone thinking block. Anthropic's own
  # streams do it too when the visible turn is empty.
  defp seed_thinking_only_response do
    key = GatewayFixtures.stored_key!(%{name: "think-#{System.unique_integer([:positive])}"})
    id = Ecto.UUID.generate()

    body = %{"model" => "m", "messages" => [%{"role" => "user", "content" => "hi"}]}
    blocks = Blocks.walk(body)

    response =
      Jason.encode!(%{
        "id" => "msg_think",
        "model" => "m",
        "role" => "assistant",
        "stop_reason" => "end_turn",
        "content" => [%{"type" => "thinking", "thinking" => "pondering", "signature" => "sig"}],
        "usage" => %{"input_tokens" => 21, "output_tokens" => 40}
      })

    # No reasoning_tokens: the engine billed 40 output tokens and said nothing
    # about how they split, which is the case that used to lose all of them.
    usage = %{"input_tokens" => 21, "output_tokens" => 40, "input_includes_cached" => false}

    Repo.insert_all("gateway_requests", [
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "thinking-only",
        session_source: "client_header",
        resolved_model: "m",
        status: "ok",
        requested_at: ~U[2026-08-03 20:00:00.000000Z],
        total_input_tokens: Pricing.total_input(usage),
        usage: usage,
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "think"),
        chain_id: "think-test",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "think-row"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      })
    ])

    Store.put(id, blocks, false, :input)

    {:ok, replayed} = Replay.response(response, :anthropic, stream: false)
    Store.put(id, Blocks.walk_response(replayed.blocks), false, :output)

    id
  end

  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(nil), do: 0

  defp derive_all(ids), do: ids |> Map.keys() |> Enum.sort() |> Enum.each(&derive(ids[&1]))
  defp derive(id), do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})

  defp span_for(id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(id),
        select: %{
          attribution_basis: r.attribution_basis,
          attribution_budget: r.attribution_budget,
          total_input_tokens: r.total_input_tokens
        }
    )
  end

  # Synthetic envelopes for shapes the 2.1.332 client no longer sends. They are
  # inline on purpose: nothing is added to the recorded corpus.
  defp synthetic_one_shots do
    persona =
      String.duplicate("You are a terse assistant that names coding sessions. ", 60)

    for {seq, window} <- [{1, "fix the login test"}, {2, "bump the deps"}, {3, "write the docs"}] do
      %{
        seq: seq,
        request: %{
          "model" => "claude-haiku-4-5",
          "max_tokens" => 64,
          "stop_sequences" => ["\n\n"],
          "system" => [%{"type" => "text", "text" => persona}],
          "messages" => [%{"role" => "user", "content" => window}]
        },
        meta: %{
          "path" => "/v1/messages?beta=true",
          "resolved_model" => "claude-haiku-4-5",
          "status" => "ok",
          "usage" => %{"input_tokens" => 900 + seq, "output_tokens" => 8}
        }
      }
    end
  end

  defp count_tokens_exchange do
    %{
      seq: 103,
      request: %{
        "model" => "claude-sonnet-5",
        "messages" => [%{"role" => "user", "content" => "count me"}]
      },
      meta: %{
        "path" => "/v1/messages/count_tokens?beta=true",
        "resolved_model" => "claude-sonnet-5",
        "status" => "ok",
        "usage" => nil
      }
    }
  end

  defp seed(exchanges \\ SessionFixture.load(@session)) do
    key = GatewayFixtures.stored_key!(%{name: "attr-#{System.unique_integer([:positive])}"})

    for exchange <- exchanges, into: %{} do
      blocks = Blocks.walk(exchange.request)
      id = Ecto.UUID.generate()
      usage = exchange.meta["usage"]

      verdict =
        Classify.classify(exchange.request, %{
          agent_id: exchange.meta["agent_id"],
          path: exchange.meta["path"]
        })

      row =
        Map.merge(Store.request_fields(blocks), %{
          id: Ecto.UUID.dump!(id),
          virtual_key_id: Ecto.UUID.dump!(key.id),
          session_id: "attribution-corpus",
          session_source: "client_header",
          agent_id: exchange.meta["agent_id"],
          resolved_model: exchange.meta["resolved_model"],
          status: exchange.meta["status"],
          requested_at: DateTime.add(~U[2026-08-03 20:00:00.000000Z], exchange.seq, :second),
          total_input_tokens: Pricing.total_input(usage),
          usage: usage,
          request_class: Atom.to_string(verdict.class),
          request_subclass: verdict.subclass && Atom.to_string(verdict.subclass),
          class_method: Atom.to_string(verdict.method),
          class_confidence: Atom.to_string(verdict.confidence),
          in_thread: verdict.in_thread?,
          unpriced: true,
          interrupted: false,
          policy_source: "test",
          idempotency_key: :crypto.hash(:sha256, "attr-#{exchange.seq}"),
          chain_id: "attr-test",
          chain_seq: exchange.seq,
          row_hash: :crypto.hash(:sha256, "attr-row-#{exchange.seq}"),
          hash_version: 1,
          inserted_at: DateTime.utc_now()
        })

      Repo.insert_all("gateway_requests", [row])
      Store.put(id, blocks, false)

      Repo.insert_all("raw_captures", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: Ecto.UUID.dump!(id),
          method: "POST",
          path: exchange.meta["path"] || "/v1/messages",
          request_body: Jason.encode!(exchange.request),
          chunk_timings: [],
          inserted_at: DateTime.utc_now()
        }
      ])

      {exchange.seq, id}
    end
  end
end
