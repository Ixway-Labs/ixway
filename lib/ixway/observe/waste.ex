defmodule Ixway.Observe.Waste do
  @moduledoc """
  What was paid for and thrown away, priced.

  Derivation measured the headline: **billed = attributable + replay_cost**, and
  replay cost was 70.9% of the corpus and 97.3% of real traffic. That is a
  token count. This turns it into money, and splits it into the parts an
  operator can act on differently.

  ## The partition, and why it cannot double-count

  Every figure here is a named part of an identity that already holds, so
  nothing is counted twice by construction rather than by care:

      billed input  = attributable + replay_tokens
      replay_tokens = cache-served replay + replay above cache-read rate
      attributable ⊇ unused tool definitions
      billed output ⊇ interrupted output

  `discarded/1` sits deliberately outside this. Its prompt tokens are a
  second question about tokens already counted above, so folding them in
  would be the one double count this partition does not make.

  * **Replay** is exactly what attribution did *not* claim, so it cannot
    overlap anything attributed.
  * **Its two halves split by billing tier, not by judgment.** Replay served
    from the provider's cache is the cache working; replay billed at write or
    uncached rates is replay above the cache-read rate, including on cache
    hits and cold starts. Cache reads are allocated first because a cache read
    is, definitionally, content already sent.
  * **Unused tool definitions are a subset of *attributed* tokens**, never of
    replay. A definition re-sent on every turn is mostly replay already, and
    counted there; what this names is the part attribution charged to the
    request whose response called no tool.
  * **Interrupted output is the other direction entirely**, so it is disjoint
    from all of the above without needing an argument.

  ## Priced from what was recorded, never re-derived

  Rates come from the row's own `cost_line_items` — the actual-side price
  provenance recorded on each row — so a waste figure is reproducible from the
  row that produced it. A row without them (everything settled before it was
  recorded) is `waste_unpriced`: its wasted *tokens* are known and its wasted
  *money* is not, which is the unpriced-is-not-zero rule applied to waste. A $0
  there would say the waste was free.

  ## The pricing policy decides an undeclared price, not this module

  A request with no declared price is costed by the operator's pricing policy
  (ADR-0300, `Ixway.Pricing.UndeclaredPrice`). Waste follows what that request
  settled, never re-deciding it:

    * **$0.00 by policy** (`policy_zero`, or the earlier `local_default`) is a
      recorded choice, so its waste is $0.00, not unknown. A subscription
      priced that way records no rate lines at all, which would otherwise read
      as a row with nothing to price from.
    * **Estimated** (`estimated_api_equivalent`) rows record estimated rates,
      so their waste is an estimate too. `report/1` returns that part as
      `estimated_usd`, and the page labels it, never as billed.
    * **Unpriced** stays unpriced.

  ## An interruption's magnitude is usually unknown, and says so

  A client that hangs up mid-stream takes the terminal usage frame with it, so
  how much output was generated and discarded was never reported. That is
  `nil` here, never `0` — and it sets `waste_unpriced` too, because neither
  the tokens nor the money are known. This was the flag's own reason for
  existing and the one case it missed: the unknown count arrived as `0`,
  failed `> 0`, and the row settled as an interruption that cost nothing. On
  live traffic that was 23 of 25 interrupted requests — the other two had a
  final count, one of them a genuine zero.

  The prompt those requests paid for *is* known, and `discarded/1` is the
  token lens on it — a cut across this partition rather than a part of it,
  reported in tokens because the count behind it is the local tokenizer's and
  never a price. ADR-0115.

  ## Derived, not settled

  Replay needs the attribution sum, which exists only after `Ixway.Observe.
  Attribute` has run, so this is the last step of `Ixway.Observe.Derive` and
  re-runs with it. Idempotent: every column is computed from inputs this step
  does not own.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key
  alias Ixway.Observe.{ContentBlock, RequestRecord, TokenAttribution}
  alias Ixway.Pricing.{TierRates, UndeclaredPrice}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  # Allocation order for replay tokens across the tiers a request was billed
  # at. Cache reads first — a cache read is content the provider already had,
  # which is what replay means — then the write tiers, then uncached input.
  @input_tiers ["cache_read", "cache_write_1h", "cache_write_5m", "cache_write", "input"]
  @cheap_tier "cache_read"

  @type report :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          requests: non_neg_integer(),
          unpriced: non_neg_integer(),
          billed_input_tokens: non_neg_integer(),
          attributable_tokens: non_neg_integer(),
          replay_tokens: non_neg_integer(),
          replay_share: float() | nil,
          replay_cached_usd: Decimal.t() | nil,
          replay_overpay_usd: Decimal.t() | nil,
          replay_cost_usd: Decimal.t() | nil,
          unused_tool_def_tokens: non_neg_integer(),
          unused_tool_def_usd: Decimal.t() | nil,
          interrupted_requests: non_neg_integer(),
          interrupted_output_tokens: non_neg_integer(),
          interrupted_output_unknown: non_neg_integer(),
          interrupted_output_usd: Decimal.t() | nil,
          total_usd: Decimal.t() | nil,
          estimated_requests: non_neg_integer(),
          estimated_usd: Decimal.t() | nil,
          policy_zero_requests: non_neg_integer()
        }

  @typedoc """
  The token lens on an interruption, which is a *cut* across the partition
  above rather than a part of it — see `discarded/1`.
  """
  @type discarded :: %{
          requests: non_neg_integer(),
          output_tokens: non_neg_integer(),
          output_unknown: non_neg_integer(),
          prompt_tokens: non_neg_integer(),
          prompt_uncounted: non_neg_integer()
        }

  ## Derivation

  @doc """
  One request's waste columns, for `Ixway.Observe.Derive` to write with the
  rest of its findings (ADR-0145). Idempotent with attribution, and read
  after it: the live attributions it prices from are queried here, so inside
  the derive transaction they are the rows attribution just wrote.

  `request` needs `:id`, `:usage`, `:cost_line_items`, `:total_input_tokens`
  and `:interrupted`, and reads `:unpriced`, `:cost_basis` and
  `:cost_provenance` when present, to price a request at $0.00 by policy.
  """
  @spec fields(request :: map()) :: keyword()
  def fields(request) do
    request
    |> Map.merge(attribution_facts(request.id))
    |> columns()
  end

  # Three facts, one pass over this request's live attributions: how much was
  # attributed on the input side, how much of that landed on tool definitions,
  # and whether the response called a tool at all.
  defp attribution_facts(request_id) do
    rows =
      Repo.all(
        from a in TokenAttribution,
          join: c in "content_blocks",
          on: c.hash == a.block_hash,
          where: a.gateway_request_id == type(^request_id, :binary_id),
          where: is_nil(a.superseded_by),
          group_by: [a.direction, c.block_type],
          select: {a.direction, c.block_type, sum(a.tokens)}
      )

    %{
      attributed_input: sum_where(rows, fn {direction, _type, _n} -> direction == "input" end),
      tool_def_tokens:
        sum_where(rows, fn {direction, type, _n} ->
          direction == "input" and type == "tool_def"
        end),
      called_tool?:
        Enum.any?(rows, fn {direction, type, _n} ->
          direction == "output" and type in ["tool_use", "server_tool_use"]
        end)
    }
  end

  defp sum_where(rows, predicate) do
    rows
    |> Enum.filter(predicate)
    |> Enum.map(fn {_direction, _type, tokens} -> to_integer(tokens) end)
    |> Enum.sum()
  end

  defp columns(request) do
    tiers = TierRates.build(request.cost_line_items, request.usage)
    inputs = Map.take(tiers, @input_tiers)
    replay = max(to_integer(request.total_input_tokens) - request.attributed_input, 0)
    tool_def_tokens = if request.called_tool?, do: 0, else: request.tool_def_tokens
    interrupted_tokens = interrupted_output_tokens(request)
    output_usd = at_output_rate(interrupted_tokens, tiers)

    {cached_usd, overpay_usd, tool_usd} =
      if Enum.all?(inputs, fn {_type, tier} ->
           is_integer(tier.tokens) and not is_nil(tier.usd)
         end) do
        {cached, overpay} = split_replay(replay, inputs)
        {cached, overpay, at_blended_input_rate(tool_def_tokens, inputs)}
      else
        {nil, nil, nil}
      end

    {cached_usd, overpay_usd, tool_usd, output_usd} =
      if policy_zero?(request) do
        {zero_if_tokens(cached_usd, replay), zero_if_tokens(overpay_usd, replay),
         zero_if_tokens(tool_usd, tool_def_tokens),
         zero_if_tokens(output_usd, interrupted_tokens)}
      else
        {cached_usd, overpay_usd, tool_usd, output_usd}
      end

    [
      replay_tokens: replay,
      replay_cached_usd: cached_usd,
      replay_overpay_usd: overpay_usd,
      unused_tool_def_tokens: tool_def_tokens,
      unused_tool_def_usd: tool_usd,
      interrupted_output_tokens: interrupted_tokens,
      interrupted_output_usd: output_usd,
      waste_unpriced:
        unpriced?(replay, cached_usd || overpay_usd) or unpriced?(tool_def_tokens, tool_usd) or
          unpriced?(interrupted_tokens, output_usd)
    ]
  end

  # $0.00 by the operator's pricing policy (ADR-0300), or the local-token
  # default it replaced: a recorded price of zero, so its known waste is
  # $0.00. Only a gap is filled; a rate line the row did record stands.
  defp policy_zero?(request) do
    Map.get(request, :unpriced) == false and
      (Map.get(request, :cost_basis) == UndeclaredPrice.zero_basis() or
         Map.get(request, :cost_provenance) == "local_default")
  end

  defp zero_if_tokens(nil, tokens) when is_integer(tokens) and tokens > 0, do: Decimal.new(0)
  defp zero_if_tokens(usd, _tokens), do: usd

  defp unpriced?(nil, _usd), do: true
  defp unpriced?(tokens, usd), do: tokens > 0 and is_nil(usd)

  # Walks the tiers in allocation order, taking each tier's tokens until the
  # replay budget is exhausted, and charging them at that tier's own effective
  # rate. Exact by construction: a tier contributes at most the tokens it was
  # billed for.
  defp split_replay(0, _tiers), do: {nil, nil}
  defp split_replay(_replay, tiers) when map_size(tiers) == 0, do: {nil, nil}

  defp split_replay(replay, tiers) do
    case Enum.reduce(@input_tiers, {nil, nil, replay}, &take_from_tier(&1, &2, tiers)) do
      {cached, overpay, 0} -> {cached, overpay}
      _incomplete -> {nil, nil}
    end
  end

  defp take_from_tier(tier, {cached, overpay, remaining}, tiers) do
    case Map.get(tiers, tier) do
      nil ->
        {cached, overpay, remaining}

      %TierRates.Tier{tokens: tokens, usd: usd} ->
        charge_tier(tier, min(remaining, tokens), tokens, usd, {cached, overpay, remaining})
    end
  end

  defp charge_tier(@cheap_tier, taken, tokens, usd, {cached, overpay, remaining}) do
    {add(cached, portion(taken, tokens, usd)), overpay, remaining - taken}
  end

  defp charge_tier(_tier, taken, tokens, usd, {cached, overpay, remaining}) do
    {cached, add(overpay, portion(taken, tokens, usd)), remaining - taken}
  end

  # The blend across every input tier the request was billed at. Attribution
  # is over blocks, which do not map to billing tiers, so a token attributed
  # to a block has no single tier of its own — the average of what this
  # request actually paid for input is the honest rate for it.
  defp at_blended_input_rate(0, _tiers), do: nil
  defp at_blended_input_rate(_tokens, tiers) when map_size(tiers) == 0, do: nil

  defp at_blended_input_rate(tokens, tiers) do
    {total_tokens, total_usd} =
      Enum.reduce(tiers, {0, Decimal.new(0)}, fn {_type, tier}, {n, usd} ->
        {n + tier.tokens, Decimal.add(usd, tier.usd)}
      end)

    portion(tokens, total_tokens, total_usd)
  end

  defp at_output_rate(nil, _tiers), do: nil
  defp at_output_rate(0, _tiers), do: nil

  defp at_output_rate(tokens, tiers) do
    case Map.get(tiers, "output") do
      %TierRates.Tier{tokens: n, usd: %Decimal{} = usd} when is_integer(n) and tokens <= n ->
        portion(tokens, n, usd)

      _unknown ->
        nil
    end
  end

  # Interrupted output was generated, billed and discarded. A non-interrupted
  # request wasted no output, so `0` there is a measured zero. An interrupted
  # one whose terminal usage never arrived wasted an *unknown* amount, and
  # that is `nil` — the unpriced-is-not-zero rule on the waste plane. This
  # clause used to run the unknown through `to_integer/1`, which is `0` for
  # `nil`, so the one case the flag below exists for reported itself as an
  # interruption that cost nothing — and indistinguishably from the genuine
  # measured zero beside it.
  defp interrupted_output_tokens(%{interrupted: true, usage: %{} = usage}) do
    case usage["output_tokens"] do
      count when is_integer(count) -> count
      _never_reported -> nil
    end
  end

  defp interrupted_output_tokens(%{interrupted: true}), do: nil
  defp interrupted_output_tokens(_request), do: 0

  defp portion(_taken, 0, _usd), do: nil
  defp portion(0, _total, _usd), do: nil

  defp portion(taken, total, %Decimal{} = usd) do
    usd |> Decimal.mult(taken) |> Decimal.div(total)
  end

  defp add(nil, value), do: value
  defp add(total, nil), do: total
  defp add(%Decimal{} = total, %Decimal{} = value), do: Decimal.add(total, value)

  ## Reporting

  @doc """
  The priced waste report for a window, or for `/waste`'s
  `Ixway.Query.Filter` — its window plus key, model, backend, class,
  cache-miss class, prefix break, person and unit, composed over the
  `:request` and `:key` bindings.

  `replay_share` is the fraction of billed input that was replay — the
  headline number, now with a price beside it.
  """
  @spec report(from :: DateTime.t(), to :: DateTime.t()) :: report()
  def report(%DateTime{} = from, %DateTime{} = to), do: report(absolute(from, to))

  @doc "Returns priced waste within the filter’s time range and request scope."
  @spec report(filter :: Filter.t()) :: report()
  def report(%Filter{} = filter) do
    {from, to} = Filter.time_bounds(filter)
    estimated = UndeclaredPrice.estimated_basis()
    zero = UndeclaredPrice.zero_basis()

    totals =
      Repo.one(
        from(r in RequestRecord,
          as: :request,
          left_join: k in Key,
          as: :key,
          on: k.id == r.virtual_key_id,
          select: %{
            requests: count(r.id),
            unpriced: filter(count(r.id), r.waste_unpriced),
            billed_input_tokens: sum(r.total_input_tokens),
            replay_tokens: sum(r.replay_tokens),
            replay_cached_usd: sum(r.replay_cached_usd),
            replay_overpay_usd: sum(r.replay_overpay_usd),
            unused_tool_def_tokens: sum(r.unused_tool_def_tokens),
            unused_tool_def_usd: sum(r.unused_tool_def_usd),
            interrupted_requests: filter(count(r.id), r.interrupted),
            interrupted_output_tokens: sum(r.interrupted_output_tokens),
            interrupted_output_unknown:
              filter(count(r.id), r.interrupted and is_nil(r.interrupted_output_tokens)),
            interrupted_output_usd: sum(r.interrupted_output_usd),
            estimated_requests:
              filter(count(r.id), not r.unpriced and r.cost_basis == ^estimated),
            estimated_usd:
              filter(
                sum(
                  coalesce(r.replay_cached_usd, 0) + coalesce(r.replay_overpay_usd, 0) +
                    coalesce(r.unused_tool_def_usd, 0) + coalesce(r.interrupted_output_usd, 0)
                ),
                not r.unpriced and r.cost_basis == ^estimated
              ),
            policy_zero_requests:
              filter(
                count(r.id),
                not r.unpriced and
                  (r.cost_basis == ^zero or r.cost_provenance == "local_default")
              )
          }
        )
        |> Filter.Ecto.apply(filter, Bindings.get(:waste))
      )

    billed = to_integer(totals.billed_input_tokens)
    replay = to_integer(totals.replay_tokens)
    replay_cost = add(totals.replay_cached_usd, totals.replay_overpay_usd)

    total =
      replay_cost |> add(totals.unused_tool_def_usd) |> add(totals.interrupted_output_usd)

    %{
      from: from,
      to: to,
      requests: totals.requests,
      unpriced: totals.unpriced,
      billed_input_tokens: billed,
      attributable_tokens: billed - replay,
      replay_tokens: replay,
      replay_share: share(replay, billed),
      replay_cached_usd: totals.replay_cached_usd,
      replay_overpay_usd: totals.replay_overpay_usd,
      replay_cost_usd: replay_cost,
      unused_tool_def_tokens: to_integer(totals.unused_tool_def_tokens),
      unused_tool_def_usd: totals.unused_tool_def_usd,
      interrupted_requests: totals.interrupted_requests,
      interrupted_output_tokens: to_integer(totals.interrupted_output_tokens),
      interrupted_output_unknown: totals.interrupted_output_unknown,
      interrupted_output_usd: totals.interrupted_output_usd,
      total_usd: total,
      estimated_requests: totals.estimated_requests,
      estimated_usd: if(total && totals.estimated_requests > 0, do: totals.estimated_usd),
      policy_zero_requests: totals.policy_zero_requests
    }
  end

  defp share(_replay, 0), do: nil
  defp share(replay, billed), do: replay / billed

  @doc """
  The same interruptions in tokens rather than dollars.

  Money is the lens `report/1` takes, and for an interruption it is usually
  blind: a client that hangs up mid-stream takes the terminal usage frame
  with it, so the discarded output has no count and therefore no price. What
  *is* known is the prompt — ixway stored those blocks and the local
  tokenizer counted them — and the tokens in it were paid for and thrown
  away just as surely.

  Four things bound what this claims.

  **It is a cut, not a part.** Those prompt tokens are already inside
  `billed_input_tokens`, split between attributable and replay like every
  other request's. This asks a different question of the same tokens — *how
  many did we pay for and discard?* — so it is deliberately **not** summed
  into `total_usd`, and the partition `report/1` guards stays exactly as it
  was.

  **It is an estimate, and never becomes a price.** `content_blocks.token_len`
  is the local tokenizer's count (ADR-0071: a weight, never a number the
  provider agreed with), so this is reported in tokens alone. Pricing it at
  the row's own rates would put a dollar figure with a provider's authority
  on a count the provider never made.

  **It is a floor.** `prompt_uncounted` is how many of these requests hold at
  least one block the tokenizer has not reached, whose tokens are missing
  from `prompt_tokens`. A fresh interruption is always in that state, which
  is why this is computed at read time rather than derived: an interrupted
  request has no attribution rows, so `Ixway.Observe.TokenizeWorker`'s
  re-derive (ADR-0078) never revisits it and a stored column would stay at
  its first, emptiest value forever. Read from the join, it heals as the
  hourly counting pass catches up.

  **Output is counted only where it was reported.** `output_tokens` sums the
  interruptions whose final usage arrived before the disconnect;
  `output_unknown` counts the rest, and they are absent from the sum rather
  than zero in it.
  """
  @spec discarded(filter :: Filter.t()) :: discarded()
  def discarded(%Filter{} = filter) do
    Map.merge(discarded_requests(filter), discarded_prompt(filter))
  end

  @doc "Counts discarded work for an absolute time interval."
  @spec discarded(from :: DateTime.t(), to :: DateTime.t()) :: discarded()
  def discarded(%DateTime{} = from, %DateTime{} = to), do: discarded(absolute(from, to))

  defp discarded_requests(filter) do
    totals =
      Repo.one(
        from(r in RequestRecord,
          as: :request,
          left_join: k in Key,
          as: :key,
          on: k.id == r.virtual_key_id,
          where: r.interrupted,
          select: %{
            requests: count(r.id),
            output_tokens: sum(r.interrupted_output_tokens),
            output_unknown: filter(count(r.id), is_nil(r.interrupted_output_tokens))
          }
        )
        |> Filter.Ecto.apply(filter, Bindings.get(:waste))
      )

    %{
      requests: totals.requests,
      output_tokens: to_integer(totals.output_tokens),
      output_unknown: totals.output_unknown
    }
  end

  # One row per *send*, not per distinct block: a prompt that repeats a block
  # paid for it twice, and the input reconstruction carries one row per
  # position (ADR-0146) — the raw rows would count only what each request
  # stored beyond its base. Input only — an output block is not part of what
  # the prompt was billed at.
  defp discarded_prompt(filter) do
    totals =
      Repo.one(
        from(r in RequestRecord,
          as: :request,
          left_join: k in Key,
          as: :key,
          on: k.id == r.virtual_key_id,
          join: b in "request_input_blocks",
          on: b.gateway_request_id == r.id,
          join: c in ContentBlock,
          on: c.hash == b.block_hash,
          where: r.interrupted,
          select: %{
            prompt_tokens: sum(c.token_len),
            prompt_uncounted:
              fragment("count(DISTINCT ?) FILTER (WHERE ? IS NULL)", r.id, c.token_len)
          }
        )
        |> Filter.Ecto.apply(filter, Bindings.get(:waste))
      )

    %{
      prompt_tokens: to_integer(totals.prompt_tokens),
      prompt_uncounted: to_integer(totals.prompt_uncounted)
    }
  end

  @doc false
  # An explicit `[from, to)` as the filter the window readers compose.
  @spec absolute(DateTime.t(), DateTime.t()) :: Filter.t()
  def absolute(%DateTime{} = from, %DateTime{} = to) do
    %Filter{entity: :requests, time_range: %{window: nil, from: from, to: to}}
  end

  ## Audit invariant

  @doc """
  Findings where the waste partition stops holding.

  Two ways it can break, both of which turn a priced report into an invented
  one: a stored `replay_tokens` that is no longer `billed − attributable`
  (derivation ran against different attributions than the ones on disk now),
  and unused tool-definition tokens exceeding what was attributed at all —
  which would mean the report is charging replay twice, once as replay and
  once as a tool definition.
  """
  @spec partition_findings(since :: DateTime.t() | nil) :: [String.t()]
  def partition_findings(since \\ nil) do
    drifted(since) ++ overlapping(since)
  end

  defp drifted(since) do
    Repo.all(
      from r in scoped(since),
        join: a in subquery(input_sums(since)),
        on: a.gateway_request_id == r.id,
        where: not is_nil(r.replay_tokens) and not is_nil(r.total_input_tokens),
        where: r.replay_tokens != r.total_input_tokens - a.total,
        select: %{
          id: type(r.id, Ecto.UUID),
          stored: r.replay_tokens,
          billed: r.total_input_tokens,
          attributed: a.total
        },
        limit: 50
    )
    |> Enum.map(fn row ->
      "request #{row.id} stores #{row.stored} replay tokens but bills #{row.billed} " <>
        "against #{row.attributed} attributed"
    end)
  end

  defp overlapping(since) do
    Repo.all(
      from r in scoped(since),
        join: a in subquery(input_sums(since)),
        on: a.gateway_request_id == r.id,
        where: r.unused_tool_def_tokens > a.total,
        select: type(r.id, Ecto.UUID),
        limit: 50
    )
    |> Enum.map(fn id ->
      "request #{id} counts more unused tool-definition tokens than it attributed at all"
    end)
  end

  defp input_sums(since) do
    from a in TokenAttribution,
      join: r in subquery(select(scoped(since), [r], %{id: r.id})),
      on: a.gateway_request_id == r.id,
      where: is_nil(a.superseded_by) and a.direction == "input",
      group_by: a.gateway_request_id,
      select: %{gateway_request_id: a.gateway_request_id, total: sum(a.tokens)}
  end

  defp scoped(nil), do: from(r in RequestRecord)
  defp scoped(since), do: from(r in RequestRecord, where: r.requested_at >= ^since)

  ## Plumbing

  defp to_integer(nil), do: 0
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
end
