defmodule Ixway.Observe.Attribute do
  @moduledoc """
  Assigns a request's billed tokens to the blocks that caused them.

  ## The budget, and what it means

  A span's budget depends on its place in the prefix graph, and the difference
  is the whole point of this module:

    * **chained** — budgeted at `prefix_delta`, the *new* content only. The
      replayed history was attributed on an ancestor, and charging it again is
      the O(n²) double count this exists to eliminate. On the reference corpus
      that is the difference between billing exchange 15 at 2,361 tokens and
      at 107,538.
    * **unchained** — budgeted at `total_input`, the whole prompt, because
      nothing upstream carried it.
    * **repeat** — an unchainable *utility* one-shot, budgeted only at the
      blocks this tenant had never sent before. See below.
    * **ineligible** — no usage to apportion, so no attribution at all. Not
      zero: the unpriced-is-not-zero rule keeps absence distinguishable from a
      measured nothing.

  `basis` records which, on every row. Summing them into one column with
  nothing distinguishing them made the reconciliation identity arithmetically
  impossible.

  ## The repeat rule

  One pathology needs its own rule: harness one-shots — Claude Code's per-Bash
  security monitor is the canonical case — re-send a large fixed persona around
  a small sliding window, and they never prefix-chain because the window moves.
  Charged as ordinary unchained roots, **26 monitor calls claimed 920k tokens
  of a 1.2M-token session for 36k of unique content.**

  So an unchained request classified `utility` attributes only what is
  genuinely new to this virtual key: blocks it has sent before are attributed
  **zero**, method and basis `repeat`, and their share falls to replay cost
  where it belongs. Novel blocks keep their proportional share, so the persona
  is not silently re-distributed onto the window either.

  This is scoped per `virtual_key_id`, which makes cross-tenant leakage of the
  "have we seen this?" signal structurally impossible — the same reasoning that
  partitions the prefix-candidate scan.

  Precedence matters and is the classifier's: `subagent > compaction > utility
  > main`. A subagent's root is a real conversation start and must keep its
  whole prompt; only utility calls are one-shots by construction.

  ## What does *not* reconcile, and why that is the product

  `Σ attributable` is deliberately less than `Σ billed`. The difference is
  **replay cost** — what was paid to re-send context already sent — and once
  named the identity is true by definition:

      billed = attributable + replay_cost

  Corpus: 1,195,658 = 347,652 + 848,006 (70.9 %). Real traffic: 97.3 % replay.
  Anyone "fixing" the shortfall by budgeting spans at `total_input` restores
  the identity and destroys the product.

  ## Exactness, and where it is not claimed

  The span total is exact by construction — `Ixway.Observe.Apportion`
  guarantees the parts sum to the budget. The *split between blocks* is an
  estimate — `Ixway.Observe.TokenEstimate`'s calibrated chars-per-token by
  block class, not raw length — and every row says so in `method`. The one
  case where a component is exact is a span with a single free block: it takes
  the entire delta, so `delta_exact` is the truth rather than a flattering
  label.

  ## The output side

  Budgeted at `output_tokens`, which is billed truth. Where a response carries
  both thinking and visible blocks and the provider **reported** a split,
  thinking takes `reasoning_tokens` exactly — zero included, which real
  fable-5 traffic sends beside a streamed thinking block — and is never
  estimated from visible text, because a client using omitted thinking sends
  an empty string while being billed hundreds of tokens for it. The remainder
  apportions across text and `tool_use` by character length. An **absent**
  split (`reasoning_tokens: nil`) is a different fact: there is no truth to
  pin, so the whole budget apportions across every block as an estimate —
  `nil || 0` minting a `usage_exact` zero was ADR-0029's finding.

  Where a response carries only one of the two, that side takes the whole
  budget. Splitting `reasoning_tokens` off and then apportioning the remainder
  across an empty list discarded it silently, which is reachable from either
  end: an OpenAI-shaped response reports reasoning tokens with no reasoning
  blocks, and a local engine can return a lone `thinking` block. Observed on
  Ollama as 40 billed output tokens attributed to nothing, on a row still
  claiming `usage_exact`.

  Output blocks only exist where capture was retained, so a no-capture
  deployment has no block-level breakdown of what came back. `output_tokens`
  is still billed, still recorded and still in every spend total — the loss is
  the breakdown, not the money.

  Thinking blocks on the input side (`thinking`, `redacted_thinking`, the
  Anthropic shape) are attributed exactly **zero**, method `usage_exact`. On
  Anthropic that is measured: replayed prior-turn thinking is stripped
  server-side and costs nothing. Where the same blocks are billed — OpenAI
  reasoning reaching an Anthropic-shape body through translation — the pin
  holds anyway, so those tokens fall on the span's visible blocks, and a
  span of only thinking sends its budget to replay cost. A Responses
  `reasoning` input item is a different block type and is not pinned: it is
  apportioned by weight like visible content, which is where OpenAI bills
  reasoning kept in context (within a tool loop, and across user turns on
  the gpt-5.6 family's default `reasoning.context: all_turns`). Never
  estimated from visible text, which for a client using omitted thinking
  would price a real cost at zero and a zero cost at hundreds.
  """

  import Ecto.Query

  alias Ixway.Observe.{Apportion, TokenAttribution, TokenEstimate, Tree}
  alias Ixway.Repo

  @thinking_types ~w(thinking redacted_thinking)
  @signature_fields ~w(block_hash direction tokens method basis agent_id)a

  @doc "Locks a request before replacing its attribution, inside the caller's transaction."
  @spec lock_request(Ecto.UUID.t()) :: :ok
  def lock_request(request_id) do
    Repo.query!(
      "SELECT id FROM gateway_requests WHERE id = $1 FOR NO KEY UPDATE",
      [Ecto.UUID.dump!(request_id)]
    )

    :ok
  end

  @doc """
  Attributes one request, replacing rows only when the calculated shares change.

  Unlike accretion this *is* idempotent: attribution rows belong to exactly one
  request. An identical calculation preserves original rows, timestamps and
  measured pins; changed calculations replace rather than duplicate them.

  Writes the rows and returns the request's own attribution columns —
  `attribution_budget`, `attribution_basis`, `attributed_at` — for the caller
  to write with the rest of its findings, in one update of the ledger row
  (ADR-0145). Empty when nothing on the input side was apportioned.
  """
  @spec attribute(request :: map()) ::
          {:ok, rows :: non_neg_integer(), columns :: keyword()} | {:skip, columns :: []}
  def attribute(request), do: request |> attribute(false) |> elem(0)

  @doc """
  Attributes a request and returns its change in live attributed tokens.

  The caller must hold `lock_request/1` in the same transaction as this call
  and the session-total update. An unchanged calculation preserves measured
  supersession pins and has zero delta. A replacement reads the prior live
  total before deletion and sums the newly inserted rows in memory, avoiding
  a second aggregate query. This does not change provider usage or money.
  """
  @spec attribute_with_delta(request :: map()) ::
          {{:ok, non_neg_integer(), keyword()} | {:skip, []}, integer()}
  def attribute_with_delta(request) do
    true = Repo.in_transaction?()
    attribute(request, true)
  end

  defp attribute(request, delta?) do
    case budget_for(request) do
      :none ->
        # Output is budgeted at `output_tokens`, which is independent of
        # anything on the input side. A request with no apportionable input
        # used to lose its response breakdown too, purely because this clause
        # returned first.
        case output_rows(request) do
          [] ->
            {_changed?, delta} = replace_rows(request.id, [], delta?)
            {{:skip, []}, delta}

          rows ->
            {_changed?, delta} = replace_rows(request.id, rows, delta?)
            {{:ok, length(rows), []}, delta}
        end

      {basis, budget} ->
        blocks = attributable_blocks(request, basis)
        {rows, attributed} = input_rows(request, blocks, budget, basis)
        rows = rows ++ output_rows(request)

        {changed?, delta} = replace_rows(request.id, rows, delta?)
        columns = attributed(attributed, basis)

        columns =
          if not changed? and request[:attributed_at],
            do: Keyword.put(columns, :attributed_at, request.attributed_at),
            else: columns

        {{:ok, length(rows), columns}, delta}
    end
  end

  # Supersession is a directed chain. Its roots are the original derivation,
  # including untouched rows; comparing those retains valid count_tokens
  # pins instead of deleting them merely because a job was retried. Include
  # agent, direction, basis and method, and retain duplicate occurrences.
  defp replace_rows(request_id, rows, delta?) do
    original =
      Repo.all(
        from a in TokenAttribution,
          left_join: replacement_of in TokenAttribution,
          on: replacement_of.superseded_by == a.id,
          where: a.gateway_request_id == ^request_id and is_nil(replacement_of.id),
          select: map(a, ^@signature_fields)
      )

    if same_shares?(original, rows) do
      {false, 0}
    else
      # The request lock covers both writers. With no original shares there
      # are no supersessions either. On replacement the live (possibly
      # measured) total remains authoritative.
      before = if delta? and original != [], do: Tree.request_total(request_id), else: 0
      if original != [], do: clear(request_id)
      if rows != [], do: Repo.insert_all(TokenAttribution, rows)
      delta = if delta?, do: Enum.sum(Enum.map(rows, & &1.tokens)) - before, else: 0
      {true, delta}
    end
  end

  defp same_shares?([], rows), do: rows == []
  defp same_shares?(original, rows), do: signature(original) == signature(rows)

  defp signature(rows) do
    rows |> Enum.map(fn row -> Enum.map(@signature_fields, &Map.get(row, &1)) end) |> Enum.sort()
  end

  @doc """
  The budget for a span and what it means, or `:none` when there is nothing to
  apportion.
  """
  @spec budget_for(request :: map()) :: {:delta | :full | :repeat, non_neg_integer()} | :none
  def budget_for(%{prefix_delta: delta}) when is_integer(delta) and delta >= 0,
    do: {:delta, delta}

  def budget_for(%{prefix_parent_id: parent}) when not is_nil(parent), do: :none

  def budget_for(%{total_input_tokens: total} = request)
      when is_integer(total) and total > 0 do
    # Unchained. A utility one-shot re-sends a persona it has sent many times
    # before; every other unchained request is a genuine conversation root.
    if request[:request_class] == "utility", do: {:repeat, total}, else: {:full, total}
  end

  def budget_for(_request), do: :none

  # A chained request's new content is the suffix beyond its parent's visible
  # prefix. An unchained one carries nothing upstream, so all of it is new —
  # the repeat rule then subtracts what this key had already sent, but that is
  # a decision about *shares* rather than about which blocks are in the span.
  defp attributable_blocks(request, basis) when basis in [:full, :repeat], do: request.blocks

  defp attributable_blocks(request, :delta) do
    inherited = request[:parent_visible_count] || 0

    request.blocks
    |> Enum.reduce({[], 0}, fn block, {kept, visible_seen} ->
      cond do
        not block.prefix_visible -> {[block | kept], visible_seen}
        visible_seen >= inherited -> {[block | kept], visible_seen + 1}
        true -> {kept, visible_seen + 1}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # No attributable blocks. The budget is real but there is nothing to hang it
  # on, so it falls to replay cost — and the span must record that it claimed
  # nothing, or the reconciliation reads a budget no row backs.
  defp input_rows(_request, [], _budget, _basis), do: {[], 0}

  defp input_rows(request, blocks, budget, basis) do
    {thinking, all_free} = Enum.split_with(blocks, &(&1.block_type in @thinking_types))
    now = DateTime.utc_now()

    # Images with sniffed dimensions are pinned first at the patch
    # formula — a fixed component subtracted before anything proportional,
    # reverted whole if the pins would overspend the budget. Only on the
    # bases where blocks are genuinely new; a repeat span's zeroing rule
    # outranks a formula.
    {image_rows, free, budget} = image_pins(request, all_free, budget, basis, now)

    # Apportion across every free block first, so a repeated persona keeps its
    # proportional weight instead of handing its share to the small novel
    # window. Zeroing happens after, and the difference becomes replay cost.
    #
    # A span whose blocks are *all* thinking has nothing to apportion onto —
    # thinking is attributed zero by rule — so the budget goes to replay cost
    # rather than to `Apportion`, which now refuses to lose it quietly.
    shares = if free == [], do: [], else: Apportion.split(budget, Enum.map(free, &weight/1))
    repeated = repeated_hashes(request, basis, free)
    method = if match?([_only], free), do: "delta_exact", else: split_method(free)

    thinking_rows =
      for block <- thinking do
        # Pinned at zero, not estimated. Exact where the provider strips
        # replayed thinking (Anthropic); where these blocks are billed
        # (translated OpenAI reasoning), their tokens fall on the visible
        # blocks' shares. Responses `reasoning` items are not these blocks.
        # See the moduledoc.
        row(request, block, 0, "usage_exact", basis, now)
      end

    free_rows =
      case cache_zones(request, free, budget, basis) do
        {segment, fresh, write_tokens, fresh_tokens} ->
          zone_rows(request, segment, write_tokens, basis, now) ++
            zone_rows(request, fresh, fresh_tokens, basis, now)

        :none ->
          proportional_rows(request, Enum.zip(free, shares), repeated, method, basis, now)
      end

    rows = thinking_rows ++ image_rows ++ free_rows
    {rows, Enum.sum(Enum.map(rows, & &1.tokens))}
  end

  defp proportional_rows(request, blocks_with_shares, repeated, method, basis, now) do
    Enum.map(blocks_with_shares, fn {block, tokens} ->
      if MapSet.member?(repeated, block.hash) do
        row(request, block, 0, "repeat", basis, now)
      else
        row(request, block, tokens, exact_method(method, basis), basis, now)
      end
    end)
  end

  # The image formula: ⌈w/28⌉ × ⌈h/28⌉ patches, exact from the
  # dimensions settlement sniffed out of the payload. Fixed components are
  # subtracted before the proportional split; if the pins alone would
  # overspend the budget — or leave a remainder with no block to carry it —
  # the whole set reverts to estimates rather than bending Σ.
  defp image_pins(request, free, budget, basis, now) when basis in [:delta, :full] do
    {images, rest} = Enum.split_with(free, &(patch_tokens(&1) != nil))
    pinned = Enum.sum(Enum.map(images, &patch_tokens/1))

    valid? =
      images != [] and pinned <= budget and
        (rest != [] or pinned == budget)

    if valid? do
      rows =
        Enum.map(images, fn block ->
          row(request, block, patch_tokens(block), "image_formula", basis, now)
        end)

      {rows, rest, budget - pinned}
    else
      {[], free, budget}
    end
  end

  defp image_pins(_request, free, budget, _basis, _now), do: {[], free, budget}

  defp patch_tokens(%{block_type: "image", image_w: w, image_h: h})
       when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    ceil(w / 28) * ceil(h / 28)
  end

  defp patch_tokens(_block), do: nil

  # The cache-zone partition, in its provably-exact form
  # only: a chained span whose parent prompt was *fully* cache-served —
  # arithmetically, `write + fresh == delta` — splits at its one TTL's last
  # breakpoint, everything through it billed at the write tier and everything
  # after at the uncached tier. Each pool's total is provider truth, so a
  # single-block pool is exact (`cache_zone_exact`); the intra-pool split is
  # still an estimate.
  #
  # Anything else — mixed TTLs, a partially cached parent, arithmetic that
  # does not close — refuses rather than estimating a boundary and pinning it
  # as exact. Head-matched rather than `length(free) > 1`, since the question
  # is "more than one free block" and `free` is every unpinned block.
  defp cache_zones(request, [_first, _second | _rest] = free, budget, :delta) do
    fresh_tokens = request[:input_tokens]

    with {ttl, write_tokens} <- sole_write_tier(request),
         true <- is_integer(fresh_tokens) and write_tokens + fresh_tokens == budget,
         boundary when not is_nil(boundary) <- last_breakpoint(free, ttl),
         {segment, fresh} <- Enum.split(free, boundary + 1),
         true <- fresh != [] or fresh_tokens == 0 do
      {segment, fresh, write_tokens, fresh_tokens}
    else
      _outside_the_exact_case -> :none
    end
  end

  defp cache_zones(_request, _free, _budget, _basis), do: :none

  defp sole_write_tier(request) do
    case {request[:cache_write_5m_tokens] || 0, request[:cache_write_1h_tokens] || 0} do
      {write_5m, 0} when write_5m > 0 -> {"5m", write_5m}
      {0, write_1h} when write_1h > 0 -> {"1h", write_1h}
      _none_or_mixed -> nil
    end
  end

  defp last_breakpoint(free, ttl) do
    {last, _next_index} =
      Enum.reduce(free, {nil, 0}, fn block, {last, index} ->
        last = if breakpoint_of?(block[:cache_control], ttl), do: index, else: last
        {last, index + 1}
      end)

    last
  end

  # A breakpoint's TTL: `%{"type" => "ephemeral"}` with no `ttl` is the 5m
  # default on the wire.
  defp breakpoint_of?(%{"ttl" => block_ttl}, ttl) when is_binary(block_ttl), do: block_ttl == ttl
  defp breakpoint_of?(%{}, ttl), do: ttl == "5m"
  defp breakpoint_of?(_no_breakpoint, _ttl), do: false

  defp zone_rows(_request, [], 0, _basis, _now), do: []

  defp zone_rows(request, blocks, pool_budget, basis, now) do
    shares = Apportion.split(pool_budget, Enum.map(blocks, &weight/1))
    method = if length(blocks) == 1, do: "cache_zone_exact", else: split_method(blocks)

    blocks
    |> Enum.zip(shares)
    |> Enum.map(fn {block, tokens} -> row(request, block, tokens, method, basis, now) end)
  end

  # Which of these blocks this virtual key has sent before. Only asked on a
  # repeat span; every other basis treats its blocks as new by construction.
  defp repeated_hashes(_request, basis, _free) when basis != :repeat, do: MapSet.new()

  #
  # One `EXISTS` per block, over the stored rows alone, stopping at the first
  # earlier send on the key. The query this replaced collected every send of
  # every block in the key's history before its `DISTINCT` — a harness's
  # system prompt is in every request it ever made. The
  # stored rows answer exactly (ADR-0146): a request stores only what its base
  # did not supply, and its base is on the same key and requested no later,
  # so every block an earlier request carried has a stored row on a request
  # no later than that one.
  defp repeated_hashes(request, :repeat, free) do
    hashes = free |> Enum.map(& &1.hash) |> Enum.uniq()
    request_id = Ecto.UUID.dump!(request.id)

    sent_before =
      from rb in "request_blocks",
        join: r in "gateway_requests",
        on: r.id == rb.gateway_request_id,
        where: rb.block_hash == parent_as(:hash).value,
        where: rb.direction == "input",
        where: r.requested_at < ^request.requested_at,
        where: r.id != ^request_id,
        # Scoped to the tenant: "have we seen this?" must never be answerable
        # across virtual keys, for the same reason the candidate scan is
        # partitioned.
        where: ^key_match(request[:virtual_key_id]),
        select: 1

    Repo.all(
      from h in fragment("SELECT unnest(?::bytea[]) AS value", ^hashes),
        as: :hash,
        where: exists(sent_before),
        select: h.value
    )
    |> MapSet.new()
  end

  defp key_match(nil), do: dynamic([_rb, r], is_nil(r.virtual_key_id))

  defp key_match(key_id),
    do: dynamic([_rb, r], r.virtual_key_id == ^Ecto.UUID.dump!(key_id))

  # Output is budgeted at what was billed for it, always — unlike the input
  # side there is no replayed history to exclude, because nothing re-sends a
  # response. That is also why output rows carry basis `full` unconditionally
  # rather than inheriting the input span's: an output row labelled `delta`
  # claims a prefix delta budgeted it, which is exactly the ambiguity
  # `basis` must never carry.
  defp output_rows(request) do
    blocks = request[:response_blocks] || []
    budget = request[:output_tokens]

    if blocks == [] or not is_integer(budget) or budget <= 0 do
      []
    else
      apportion_output(request, blocks, budget)
    end
  end

  defp apportion_output(request, blocks, budget) do
    {thinking, visible} = Enum.split_with(blocks, &(&1.block_type in @thinking_types))

    # Billing truth when the provider reported one — including an explicit
    # zero, which real traffic carries on fable-5 responses
    # (`output_tokens_details.thinking_tokens: 0` beside a streamed thinking
    # block). A missing count is a different fact entirely: NULL means the
    # provider stated no split, and minting `usage_exact` from `nil || 0`
    # is an invented measurement, which is exactly the dishonesty to rule out.
    # With no reported split and both sides present, the whole budget
    # apportions across every block by estimated tokens, method `estimate`.
    reasoning = request[:reasoning_tokens]

    if is_nil(reasoning) and thinking != [] and visible != [] do
      blind_output_rows(request, blocks, budget)
    else
      split_output_rows(request, thinking, visible, budget, min(reasoning || 0, budget))
    end
  end

  # No provider split to lean on: one span, one estimate, nothing exact.
  defp blind_output_rows(request, blocks, budget) do
    shares = Apportion.split(budget, Enum.map(blocks, &weight/1))
    now = DateTime.utc_now()

    method = split_method(blocks)

    blocks
    |> Enum.zip(shares)
    |> Enum.map(fn {block, tokens} ->
      row(request, block, tokens, method, :full, now, "output")
    end)
  end

  defp split_output_rows(request, thinking, visible, budget, reasoning) do
    # Every branch must spend the whole budget. Deducting `reasoning` and then
    # splitting the remainder across an empty list silently discarded it —
    # which is reachable two ways: a reasoning-token count with no thinking
    # block stored (the OpenAI shape), and a response whose only block *is*
    # thinking (observed on Ollama, where 40 billed output tokens attributed
    # to nothing while the row claimed `usage_exact`).
    {thinking_budget, visible_budget} =
      cond do
        visible == [] -> {budget, 0}
        thinking == [] -> {0, budget}
        true -> {reasoning, budget - reasoning}
      end

    thinking_shares = share(thinking_budget, Enum.map(thinking, fn _block -> 1 end))
    visible_shares = share(visible_budget, Enum.map(visible, &weight/1))
    now = DateTime.utc_now()

    thinking_rows =
      thinking
      |> Enum.zip(thinking_shares)
      |> Enum.map(fn {block, tokens} ->
        method = if length(thinking) == 1, do: "usage_exact", else: "estimate"
        row(request, block, tokens, method, :full, now, "output")
      end)

    visible_rows =
      visible
      |> Enum.zip(visible_shares)
      |> Enum.map(fn {block, tokens} ->
        method = if length(visible) == 1, do: "usage_exact", else: split_method(visible)
        row(request, block, tokens, method, :full, now, "output")
      end)

    thinking_rows ++ visible_rows
  end

  # What a block is *worth*, not how long it is (ADR-0071). A block counted by
  # the local tokenizer weighs what it counted — zero is a real count, not a
  # missing one — and everything else falls back to `TokenEstimate`, which is
  # calibrated per block class so a dense `tool_result` beside prose no longer
  # splits as though a character cost the same in both.
  #
  # Raw `char_len` is not merely imprecise here but wrong for images: an
  # image's length is its base64 payload, ~252k characters against a text
  # block's 1.5k, so an unsniffed image took ~166x a text block's share of a
  # span while being worth about 1,600 tokens.
  defp weight(%{token_len: tokens}) when is_integer(tokens), do: tokens * 1.0
  defp weight(block), do: TokenEstimate.weight(block)

  # What a proportional split should call itself. A span is only counted if
  # *every* block in it was: weighing one block by a tokenizer and its
  # neighbour by a chars-per-token average produces a ratio neither method
  # would have produced, so the honest label for a mixed span is the weaker
  # of the two.
  defp split_method(blocks) do
    if Enum.all?(blocks, &match?(%{token_len: count} when is_integer(count), &1)),
      do: "local_tokenizer",
      else: "estimate"
  end

  # The `cond` above guarantees an empty side is given a zero budget, so this
  # never hides a real loss — it just keeps the two calls symmetrical.
  defp share(0, []), do: []
  defp share(budget, weights), do: Apportion.split(budget, weights)

  # A single free block takes the entire delta, so the component is as exact as
  # the budget — but only on a delta basis, where "the entire delta" is what it
  # took. Every other label passes through: this clause exists to stop
  # `delta_exact` appearing off a delta, not to overwrite what the split
  # already decided about itself.
  defp exact_method("delta_exact", :delta), do: "delta_exact"
  defp exact_method("delta_exact", _other_basis), do: "estimate"
  defp exact_method(method, _basis), do: method

  # Loaded (string) UUIDs throughout: these rows go through an Ecto schema.
  # The one schemaless write below takes the dumped binary instead.
  defp row(request, block, tokens, method, basis, now, direction \\ "input") do
    %{
      id: Ecto.UUID.generate(),
      gateway_request_id: request.id,
      agent_id: request[:derived_agent_id],
      block_hash: block.hash,
      direction: direction,
      tokens: tokens,
      method: method,
      basis: Atom.to_string(basis),
      inserted_at: now
    }
  end

  defp clear(request_id) do
    Repo.delete_all(from a in TokenAttribution, where: a.gateway_request_id == ^request_id)
  end

  defp attributed(budget, basis) do
    [
      attribution_budget: budget,
      attribution_basis: Atom.to_string(basis),
      attributed_at: DateTime.utc_now()
    ]
  end
end
