defmodule Ixway.Observe.CacheTruth do
  @moduledoc """
  What the provider's prompt cache did with each request, derived from what
  the provider reported.

  Compression that rewrites a prompt can turn every later prompt-cache hit
  into a miss; Headroom reported exactly that after shipping compression. This
  module measures cache behaviour for our traffic from columns the observation
  plane already settles, before request shaping rewrites a byte. Nothing here touches the request path: it
  is a `Ixway.Observe.Derive` step, re-runnable over history with
  `mix ixway.reingest`.

  ## The classes, and why they come from usage rather than the graph

  Every derived request lands in exactly one of `hit`, `cold_start`,
  `ttl_expiry`, `prefix_change`, `uncached`, or an honest `unknown`. The
  prefix graph looked like the obvious source and is the wrong one: on a
  real-traffic corpus **5,287 prefix roots read from the cache** (utility
  one-shots sharing a persona, breaks after the breakpoint) and **613 chained
  requests never touch it**. The provider's `cache_read` / `cache_write` are
  the truth, and the graph only supplies the *predecessor* to judge them
  against.

  The judgment is exact integer arithmetic, not a tolerance. A request whose
  prefix matched reads **exactly** its predecessor's `read + write` — the
  cached prefix grew by what the predecessor wrote. Measured on 8,069 chained
  Anthropic requests: 7,929 (98.3%) satisfy the equality, 119 read more (a
  breakpoint placed further along — still a hit), 21 fall short. Falling
  short is the miss, and the gap since the predecessor's request started,
  against the TTL its write tier implies, tells `ttl_expiry` from
  `prefix_change`.

  ## The cache clock

  Anthropic measures a cache entry's lifetime from the *start* of the
  request that writes or reads it, not from the end of its response, and
  each read refreshes it: time a long response spends streaming counts
  against the TTL. So the gap runs from the predecessor's `requested_at`,
  never its `completed_at`. Measuring from completion turned a long response
  followed by a late turn into a confident `prefix_change` that was an
  expiry; derive version 9 reclassifies rows judged on that clock.

  ## The TTL tier: requested first, reported second

  The tier a cached prefix lives in is what the predecessor *asked for*, so
  the tier is read from the TTLs of the `cache_control` breakpoints in the
  predecessor's stored input (`request_blocks.cache_control`; no `ttl` is the
  5m default on the wire, as in `Ixway.Observe.Attribute`). The write tiers
  in its usage are only a fallback, because a predecessor that merely read
  refreshed an entry its usage never names (the case version 9 left
  `unknown`). The choice, recorded as `ttl_source` in the detail:

  - one requested tier, no contradicting write: that tier (`requested`);
  - requested 5m and 1h together: **mixed**. The 5m tail is the first part to
    expire (1-hour entries must precede 5-minute ones), so the judgment uses
    5 minutes, and `ttl_mixed: true` is recorded so a later TTL-expiry
    finding can abstain rather than lean on it;
  - a reported write tier the request did not ask for (requested 1h, wrote
    5m, or the reverse): **conflict**. Neither source is trusted, the tier is
    left unknown, `ttl_conflict: true` and the reported tier are recorded,
    and only the two decisive ends (inside 5 minutes, past an hour) classify;
  - no breakpoint in the predecessor's input: the reported-usage logic as
    before (`reported`, or `none` when it names no tier).

  The requested tiers are read at derive time only, from the predecessor's
  stored blocks, and only when a request's read fell short: a hit never pays
  for the lookup. `Derive` is the sole caller; nothing on the gateway request
  path reads this module.

  ## Reingesting rows derived before version 10

  Rows derived under version 9 or earlier keep their old `derive_version`,
  which is how they stay identifiable. Affected rows are those with a short
  read (`cache_miss_detail->>'shortfall'` present) whose predecessor
  requested a TTL: chiefly `ttl_tier_unknown` unknowns, and
  `prefix_change` / `ttl_expiry` calls that rested on the reported tier. Dry
  run first: `mix ixway.reingest --stale` in its dry-run mode (see
  `mix help ixway.reingest`) inventories rows below
  `Ixway.Observe.Derive.derive_version/0` without writing, and
  `mix ixway.cache_truth` compares the class partition before and after.
  Reingest only re-derives `cache_miss_class`, `cache_miss_detail` and
  `frozen_floor_message_index`: derived columns. The settled ledger and other
  immutable money (`cost_usd`, `cost_line_items`, usage) are never rewritten.

  The TTL is the shortest tier the predecessor wrote: a 5-minute write is
  the tail of the cached prefix (1-hour entries must precede 5-minute ones),
  so it is the first part to expire. A predecessor that only read refreshed
  an entry whose tier its usage does not state. A gap inside 5 minutes is
  inside every tier and a gap past an hour is past every tier; between the
  two the class is `unknown` with `ttl_tier_unknown`, not a guessed tier.

  Only Anthropic-shaped usage — explicit 5m/1h write tiers on the
  passthrough path — reaches this judgment. Implicit caches (OpenAI-style,
  and anything translated by `req_llm`) never claim an expiry or a prefix
  change; their misses stay `unknown`.

  The predecessor is the prefix parent when there is one, else the agent's
  previous request — so a compaction, a toolset change or a system-prompt
  change lands as `prefix_change` with the break reason in the detail, which
  is the cause named, and a subagent's first request (no predecessor in its
  own agent) is judged by its usage alone.

  ## The frozen floor

  The cached prefix walked to a message index: how many leading messages the
  provider already held, estimated by `Ixway.Observe.TokenEstimate` and
  snapped to a `cache_control` breakpoint when one sits within 15% of the
  estimate, since the provider caches *to a breakpoint*. Capped so the
  trailing message is never frozen. `Ixway.Observe.ShapeSavings` reads it to
  place a shaped block in its price tier; it is proven here on recorded
  traffic, and the method (`breakpoint` / `estimate`) is recorded beside it.

  ## Derived, not settled

  Re-derives identically from the same inputs — every column is computed
  from rows this step does not own — which a double run of
  `mix ixway.reingest` confirms.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Observe.{RequestRecord, TokenEstimate, Waste}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @classes ~w(hit cold_start ttl_expiry prefix_change uncached unknown)

  @ttl_5m_seconds 300
  @ttl_1h_seconds 3_600

  # How near a breakpoint's cumulative estimate must be to the reported read
  # to be taken as the floor. The estimate is ±15% on JSON-heavy blocks.
  @snap_tolerance 0.15

  @typedoc "The predecessor a request's cache reads are judged against."
  @type predecessor :: %{
          required(:kind) => :prefix | :agent,
          optional(:id) => Ecto.UUID.t() | nil,
          required(:usage) => map() | nil,
          optional(:completed_at) => DateTime.t() | nil,
          optional(:requested_ttls) => [String.t()] | nil,
          required(:requested_at) => DateTime.t() | nil,
          required(:break) => String.t() | nil
        }

  @typedoc "Everything `classify/1` reads."
  @type facts :: %{
          optional(:egress_path) => String.t() | nil,
          usage: map() | nil,
          breakpoints: non_neg_integer(),
          predecessor: predecessor() | nil,
          requested_at: DateTime.t()
        }

  @typedoc "One input block in request order, as the frozen-floor walk sees it."
  @type block :: %{
          required(:section) => String.t(),
          required(:message_index) => non_neg_integer() | nil,
          required(:block_type) => String.t(),
          required(:char_len) => non_neg_integer() | nil,
          optional(:image_w) => pos_integer() | nil,
          optional(:image_h) => pos_integer() | nil,
          required(:cache_control) => map() | nil
        }

  @doc "The closed list of classes; the audit rejects anything else."
  @spec classes() :: [String.t()]
  def classes, do: @classes

  @doc """
  Classifies one request from its usage, its breakpoints and its predecessor.

  Pure. Returns the class and a detail map (string keys, JSON-safe) carrying
  the numbers the class was read from, so a row is legible on its own.
  """
  @spec classify(facts :: facts()) :: {String.t(), map()}
  def classify(facts) do
    case reported_cache(facts) do
      {:compare, read, write} -> classify_usage(read, write, facts)
      result -> result
    end
  end

  defp reported_cache(%{usage: usage} = facts) when is_map(usage) do
    read = usage["cache_read_tokens"]
    write = usage["cache_write_tokens"]
    write_5m = usage["cache_write_5m_tokens"]
    write_1h = usage["cache_write_1h_tokens"]

    cond do
      is_nil(usage["input_tokens"]) ->
        {"unknown", %{"reason" => "no_usage"}}

      not Enum.any?([read, write, write_5m, write_1h], &is_integer/1) ->
        {"unknown", %{"reason" => "cache_usage_not_reported"}}

      true ->
        classify_reported_cache(read, write, write_5m, write_1h, facts)
    end
  end

  defp reported_cache(_facts), do: {"unknown", %{"reason" => "no_usage"}}

  defp classify_reported_cache(read, write, write_5m, write_1h, %{egress_path: "req_llm"})
       when read in [nil, 0] and write in [nil, 0] and write_5m in [nil, 0] and
              write_1h in [nil, 0],
       do: {"unknown", %{"reason" => "translated_zero_cache_usage_unverified"}}

  defp classify_reported_cache(read, write, write_5m, write_1h, %{usage: usage} = facts) do
    cond do
      usage["input_includes_cached"] == true or facts[:egress_path] == "req_llm" ->
        classify_implicit_cache(read, write, write_5m, write_1h)

      is_integer(write_5m) or is_integer(write_1h) ->
        explicit_usage(int(read), writes(usage), facts)

      is_integer(read) and read > 0 ->
        {"hit", %{"read" => read, "reason" => "partial_cache_usage"}}

      true ->
        {"unknown", %{"reason" => "partial_cache_usage"}}
    end
  end

  # OpenAI-style caches can be implicit and need no cache_control breakpoint.
  # A reported read proves a hit; their usage alone cannot establish why a
  # subsequent read was smaller, or whether a write was a cold start.
  defp classify_implicit_cache(read, _write, _write_5m, _write_1h)
       when is_integer(read) and read > 0,
       do: {"hit", %{"read" => read, "reason" => "reported_cache_read"}}

  defp classify_implicit_cache(0, 0, 0, 0),
    do: {"uncached", %{"reason" => "reported_zero_cache_activity"}}

  defp classify_implicit_cache(_read, _write, _write_5m, _write_1h),
    do: {"unknown", %{"reason" => "implicit_cache_outcome_unknown"}}

  defp explicit_usage(0, 0, %{breakpoints: breakpoints}) do
    reason = if breakpoints == 0, do: "no_breakpoints", else: "not_cached_by_provider"
    {"uncached", %{"reason" => reason, "breakpoints" => breakpoints}}
  end

  defp explicit_usage(read, write, _facts), do: {:compare, read, write}

  defp classify_usage(read, write, %{predecessor: nil}) do
    detail = %{"read" => read, "write" => write, "predecessor" => nil}
    if read > 0, do: {"hit", detail}, else: {"cold_start", detail}
  end

  defp classify_usage(read, write, %{predecessor: %{usage: nil}} = facts),
    do: classify_usage(read, write, %{facts | predecessor: nil})

  defp classify_usage(read, write, %{predecessor: pred} = facts) do
    expected = int(pred.usage["cache_read_tokens"]) + writes(pred.usage)

    detail =
      %{
        "read" => read,
        "write" => write,
        "expected_read" => expected,
        "predecessor" => Atom.to_string(pred.kind)
      }
      |> put_break(pred.break)

    cond do
      expected == 0 and read > 0 -> {"hit", detail}
      expected == 0 -> {"cold_start", detail}
      read >= expected -> {"hit", detail}
      true -> short(read, expected, pred, facts, detail)
    end
  end

  # The cached prefix shrank. Past the TTL the cache forgot it; inside the
  # TTL something before the breakpoint changed. The clock starts when the
  # predecessor's request did, not when its response finished ("The cache
  # clock" in the moduledoc).
  defp short(read, expected, pred, facts, detail) do
    detail = Map.put(detail, "shortfall", expected - read)

    case pred[:requested_at] do
      %DateTime{} = since ->
        gap = DateTime.diff(facts.requested_at, since, :second)
        {ttl, basis, extra} = ttl_tier(pred)

        detail =
          detail
          |> Map.merge(extra)
          |> Map.merge(%{
            "gap_seconds" => gap,
            "gap_from" => "predecessor_requested_at",
            "ttl_seconds" => ttl,
            "ttl_basis" => basis
          })

        judge_gap(gap, ttl, detail)

      nil ->
        {"unknown", Map.put(detail, "reason", "predecessor_clock_unknown")}
    end
  end

  # An unknown tier is still decisive at either end: inside 5 minutes is
  # inside every tier, past an hour is past every tier.
  defp judge_gap(gap, nil, detail) when gap <= @ttl_5m_seconds, do: {"prefix_change", detail}
  defp judge_gap(gap, nil, detail) when gap > @ttl_1h_seconds, do: {"ttl_expiry", detail}

  defp judge_gap(_gap, nil, detail),
    do: {"unknown", Map.put(detail, "reason", "ttl_tier_unknown")}

  defp judge_gap(gap, ttl, detail) when gap > ttl, do: {"ttl_expiry", detail}
  defp judge_gap(_gap, _ttl, detail), do: {"prefix_change", detail}

  defp put_break(detail, nil), do: detail
  defp put_break(detail, break), do: Map.put(detail, "break", break)

  # The TTL tier the predecessor's cache entries live in, what it rests on,
  # and the provenance to record ("The TTL tier" in the moduledoc). Returns
  # `{seconds | nil, basis, extra_detail}`.
  defp ttl_tier(pred) do
    requested = requested_tiers(pred[:requested_ttls])
    reported = reported_tiers(pred.usage)

    case {requested, reported -- requested} do
      {[], _} -> reported_ttl(pred.usage, reported)
      {_, [_ | _] = contradicted} -> conflicted_ttl(requested, contradicted)
      {["5m"], []} -> {@ttl_5m_seconds, "requested_5m", requested_detail(requested, false)}
      {["1h"], []} -> {@ttl_1h_seconds, "requested_1h", requested_detail(requested, false)}
      {_both, []} -> {@ttl_5m_seconds, "requested_mixed", requested_detail(requested, true)}
    end
  end

  defp requested_detail(requested, mixed),
    do: %{"ttl_source" => "requested", "ttl_requested" => requested, "ttl_mixed" => mixed}

  defp conflicted_ttl(requested, contradicted) do
    {nil, "requested_reported_conflict",
     %{
       "ttl_source" => "conflict",
       "ttl_conflict" => true,
       "ttl_requested" => requested,
       "ttl_reported" => contradicted
     }}
  end

  # The reported-usage fallback. The shortest tier written expires first,
  # since 1-hour entries precede 5-minute ones. A predecessor that wrote
  # nothing refreshed an entry whose tier its usage does not name: `nil`,
  # never an assumed 5 minutes. Both tiers written is mixed.
  defp reported_ttl(usage, reported) do
    mixed = %{"ttl_source" => "reported", "ttl_mixed" => length(reported) > 1}

    cond do
      int(usage["cache_write_5m_tokens"]) > 0 -> {@ttl_5m_seconds, "write_5m", mixed}
      int(usage["cache_write_1h_tokens"]) > 0 -> {@ttl_1h_seconds, "write_1h", mixed}
      true -> {nil, "unknown", %{"ttl_source" => "none", "ttl_mixed" => false}}
    end
  end

  defp requested_tiers(ttls) when is_list(ttls),
    do: ttls |> Enum.filter(&(&1 in ["5m", "1h"])) |> Enum.uniq() |> Enum.sort(:desc)

  defp requested_tiers(_not_loaded), do: []

  defp reported_tiers(usage) do
    Enum.filter(
      [{"5m", "cache_write_5m_tokens"}, {"1h", "cache_write_1h_tokens"}],
      fn {_tier, key} -> int(usage[key]) > 0 end
    )
    |> Enum.map(&elem(&1, 0))
  end

  @doc """
  The distinct TTL tiers (`"5m"`, `"1h"`) a request's `cache_control`
  breakpoints asked for, from its blocks' `cache_control` maps. No `ttl` is
  the 5m default on the wire. Pure.
  """
  @spec requested_ttls(cache_controls :: [map() | nil]) :: [String.t()]
  def requested_ttls(cache_controls) do
    cache_controls
    |> Enum.flat_map(fn
      %{"ttl" => ttl} when is_binary(ttl) -> [ttl]
      %{} -> ["5m"]
      _none -> []
    end)
    |> Enum.uniq()
    |> Enum.sort(:desc)
  end

  defp writes(usage),
    do:
      int(usage["cache_write_tokens"]) + int(usage["cache_write_5m_tokens"]) +
        int(usage["cache_write_1h_tokens"])

  defp int(nil), do: 0
  defp int(value) when is_integer(value), do: value

  @doc """
  Walks the reported cache read against the request's input blocks to the
  number of leading messages the provider already held.

  Pure. `message_index` is `nil` when nothing was read; otherwise the count
  of fully-frozen messages, never reaching the trailing one.
  """
  @spec frozen_floor(blocks :: [block()], cache_read :: non_neg_integer()) :: %{
          message_index: non_neg_integer() | nil,
          method: String.t(),
          estimated_tokens: non_neg_integer()
        }
  def frozen_floor(blocks, cache_read) when blocks == [] or cache_read == 0,
    do: %{message_index: nil, method: "none", estimated_tokens: 0}

  def frozen_floor(blocks, cache_read) do
    {walked, _total} =
      Enum.map_reduce(blocks, 0, fn block, acc ->
        cumulative = acc + TokenEstimate.tokens(block)
        {{cumulative, block}, cumulative}
      end)

    last_message = walked |> Enum.map(fn {_c, b} -> b.message_index || 0 end) |> Enum.max()

    case snap_to_breakpoint(walked, cache_read) do
      {cumulative, block} ->
        %{
          message_index: frozen_messages(walked, block, last_message),
          method: "breakpoint",
          estimated_tokens: cumulative
        }

      nil ->
        estimated_floor(walked, cache_read, last_message)
    end
  end

  # No breakpoint near the read: the last block the estimate still covers.
  defp estimated_floor(walked, cache_read, last_message) do
    walked
    |> Enum.take_while(fn {cumulative, _b} -> cumulative <= cache_read end)
    |> List.last()
    |> case do
      nil ->
        %{message_index: 0, method: "estimate", estimated_tokens: 0}

      {cumulative, block} ->
        %{
          message_index: frozen_messages(walked, block, last_message),
          method: "estimate",
          estimated_tokens: cumulative
        }
    end
  end

  defp snap_to_breakpoint(walked, cache_read) do
    walked
    |> Enum.filter(fn {cumulative, block} ->
      is_map(block.cache_control) and abs(cumulative - cache_read) <= @snap_tolerance * cache_read
    end)
    |> Enum.min_by(fn {cumulative, _b} -> abs(cumulative - cache_read) end, fn -> nil end)
  end

  # Messages strictly before the floor block's message are frozen; the floor
  # block's own message counts only if the floor is its last block. The
  # tools and system sections precede every message, so a floor there
  # freezes none.
  defp frozen_messages(_walked, %{section: section}, _last) when section != "messages", do: 0

  defp frozen_messages(walked, block, last_message) do
    index = block.message_index || 0

    last_of_message? =
      walked
      |> Enum.drop_while(fn {_c, b} -> b != block end)
      |> Enum.drop(1)
      |> Enum.all?(fn {_c, b} -> b.message_index != index end)

    frozen = if last_of_message?, do: index + 1, else: index
    min(frozen, last_message)
  end

  ## Derivation

  @doc """
  One request's class and frozen floor, for `Ixway.Observe.Derive` to write
  with the rest of its findings (ADR-0145). Runs after accretion, whose
  agent it reads.

  `request` needs `:id`, `:usage`, `:egress_path`, `:requested_at`,
  `:prefix_parent_id`, `:prefix_break` and `:derived_agent_id`, and the
  prefix parent's `:usage`, `:completed_at` and `:requested_at` as
  `:parent` when it has one. `blocks` is its input sequence in order, with
  `:section`, `:message_index`, `:block_type`, `:char_len`, `:image_w`,
  `:image_h` and `:cache_control`.
  """
  @spec fields(request :: map(), blocks :: [map()]) :: keyword()
  def fields(request, blocks) do
    breakpoints = Enum.count(blocks, &is_map(&1.cache_control))

    facts = %{
      usage: request.usage,
      egress_path: request.egress_path,
      breakpoints: breakpoints,
      requested_at: request.requested_at
    }

    {class, detail} =
      case reported_cache(facts) do
        {:compare, read, write} ->
          classify_with_requested_ttls(
            read,
            write,
            Map.put(facts, :predecessor, predecessor(request))
          )

        result ->
          result
      end

    floor = frozen_floor(blocks, int(request.usage && request.usage["cache_read_tokens"]))

    [
      cache_miss_class: class,
      cache_miss_detail:
        Map.merge(detail, %{
          "frozen_floor_method" => floor.method,
          "frozen_floor_tokens" => floor.estimated_tokens
        }),
      frozen_floor_message_index: floor.message_index
    ]
  end

  # The predecessor's requested tiers only matter when a read fell short
  # (`short/5`), so they are read from its stored blocks only then.
  defp classify_with_requested_ttls(read, write, facts) do
    case classify_usage(read, write, facts) do
      {_class, %{"shortfall" => _}} when is_map(facts.predecessor) ->
        requested = facts.predecessor.id |> Sequence.cache_controls() |> requested_ttls()
        pred = %{facts.predecessor | requested_ttls: requested}
        classify_usage(read, write, %{facts | predecessor: pred})

      result ->
        result
    end
  end

  # The prefix parent arrives with the request, read in the same query.
  defp predecessor(%{prefix_parent_id: parent_id, parent: %{} = parent})
       when not is_nil(parent_id) do
    %{
      kind: :prefix,
      id: parent_id,
      requested_ttls: nil,
      usage: parent.usage,
      completed_at: parent.completed_at,
      requested_at: parent.requested_at,
      break: nil
    }
  end

  defp predecessor(%{derived_agent_id: nil}), do: nil

  # The agent's previous request with usage. Scoped to the agent rather than
  # the session so a subagent's root is not judged against the main thread's
  # prefix, which it never shared.
  defp predecessor(request) do
    Repo.one(
      from r in RequestRecord,
        where: r.derived_agent_id == ^request.derived_agent_id,
        where: r.requested_at < ^request.requested_at,
        where: r.id != ^request.id,
        where: not is_nil(r.usage),
        order_by: [desc: r.requested_at],
        limit: 1,
        select: %{
          kind: :agent,
          id: r.id,
          requested_ttls: nil,
          usage: r.usage,
          completed_at: r.completed_at,
          requested_at: r.requested_at,
          break: ^request.prefix_break
        }
    )
  end

  ## Reporting and audit

  @typedoc "One cell of the partition: a class within a pricing slice."
  @type cell :: %{
          class: String.t(),
          unpriced: boolean(),
          requests: non_neg_integer(),
          write_tokens: non_neg_integer(),
          replay_overpay_usd: Decimal.t() | nil
        }

  @doc """
  The partition over a window, by class and by priced/UNPRICED slice, with
  the cache-write tokens and the replay overpay each class carries — the
  overpay is the waste report's number, here attributed to the miss that caused it.
  """
  @spec report(from :: DateTime.t(), to :: DateTime.t()) :: [cell()]
  def report(%DateTime{} = from, %DateTime{} = to), do: report(Waste.absolute(from, to))

  @doc "The partition over `/waste`'s `Ixway.Query.Filter`, on the same bindings `Ixway.Observe.Waste.report/1` reads."
  @spec report(filter :: Filter.t()) :: [cell()]
  def report(%Filter{} = filter) do
    Repo.all(
      from(r in RequestRecord,
        as: :request,
        left_join: k in Key,
        as: :key,
        on: k.id == r.virtual_key_id,
        where: not is_nil(r.cache_miss_class),
        # Split on whether the row's *waste* could be priced, the same flag
        # `Ixway.Observe.Waste.report/1` counts, not on the request's own
        # cost: a request at $0.00 by policy prices its waste at $0.00.
        group_by: [r.cache_miss_class, r.waste_unpriced],
        order_by: [r.waste_unpriced, r.cache_miss_class],
        select: %{
          class: r.cache_miss_class,
          unpriced: r.waste_unpriced,
          requests: count(r.id),
          write_tokens:
            sum(
              coalesce(fragment("(?->>'cache_write_tokens')::bigint", r.usage), 0) +
                coalesce(fragment("(?->>'cache_write_5m_tokens')::bigint", r.usage), 0) +
                coalesce(fragment("(?->>'cache_write_1h_tokens')::bigint", r.usage), 0)
            ),
          replay_overpay_usd: sum(r.replay_overpay_usd)
        }
      )
      |> Filter.Ecto.apply(filter, Bindings.get(:waste))
    )
    |> Enum.map(fn cell -> %{cell | write_tokens: to_integer(cell.write_tokens)} end)
  end

  @doc """
  Audit findings: a derived row without a class, a class off the list, or an
  `unknown` that does not say why. The classes partition by construction
  (one column, one value), so what is audited is that every row has one.
  """
  @spec partition_findings(since :: DateTime.t() | nil) :: [String.t()]
  def partition_findings(since \\ nil) do
    unclassified =
      Repo.aggregate(
        from(r in scoped(since),
          where: not is_nil(r.derived_at) and r.derive_version >= 5,
          where: is_nil(r.cache_miss_class) or r.cache_miss_class not in ^@classes
        ),
        :count
      )

    reasonless =
      Repo.aggregate(
        from(r in scoped(since),
          where: r.cache_miss_class == "unknown",
          where: is_nil(fragment("?->>'reason'", r.cache_miss_detail))
        ),
        :count
      )

    List.flatten([
      if(unclassified > 0,
        do: ["#{unclassified} derived request(s) carry no cache-miss class"],
        else: []
      ),
      if(reasonless > 0,
        do: ["#{reasonless} request(s) classified unknown give no reason"],
        else: []
      )
    ])
  end

  # Schemaless: `derive_version` is written by the deriver and not on the
  # `RequestRecord` schema.
  defp scoped(nil), do: from(r in "gateway_requests")
  defp scoped(since), do: from(r in "gateway_requests", where: r.requested_at >= ^since)

  defp to_integer(nil), do: 0
  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
end
