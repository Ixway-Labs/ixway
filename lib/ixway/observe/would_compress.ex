defmodule Ixway.Observe.WouldCompress do
  @moduledoc """
  What request-shaping compression *could* save on recorded traffic, measured before
  a byte of it is built.

  The would-compress estimate: which recorded tool-result blocks pass
  Headroom's floors, what each compressor family would do to them, and what
  that is worth per traffic slice. A derivation over recorded rows — no new
  columns, nothing on the request path — so the answer re-runs over history.

  ## Floors

  Headroom skips a block under **512 bytes** (Rust) or **50 tokens** (Python);
  below that the bookkeeping costs more than the saving. `eligible?/1` applies
  both, with the token side estimated by `Ixway.Observe.TokenEstimate` — the
  same cheap chars-per-token arithmetic request shaping would use on the request path.

  ## Families, and which numbers are measured

  `family/1` is a structural sniff over the tool result's inner text, cheap
  and linear in the content: JSON parses → array or object; unified-diff
  markers → diff; a majority of `path:line:` lines → search output; a majority
  of lines carrying a log level, a stack frame, or an ISO-8601 timestamp →
  log; else text.

  Only one family is **measured**. A JSON array of uniform maps gets
  Headroom's lossless schema compaction — a `[N]{key:type,...}` header and
  one CSV row per element — actually rendered by
  `Ixway.Shape.Families.Compaction`, the shaping family that applies it on
  the request path; `compact/1` and `decompact/1` here delegate to it, so
  the number this report projects and the bytes that family forwards come
  from one implementation. Compaction wins only when it saves at least 15%
  (Headroom's rule) and its inverse reproduces the rows; otherwise the block
  is reported as passthrough. A non-uniform array, any JSON object, and
  plain text are passthrough: v1 is lossless-only and there is no lossless
  text fold.

  `:search`, `:diff` and `:log` are measured too since their lossless
  families shipped (`Ixway.Shape.Families.Search`, ripgrep's heading form;
  `Ixway.Shape.Families.Diff`, the derivable `---`/`+++` pair dropped;
  `Ixway.Shape.Families.Log`, run-length and shared-end folds): the
  estimator renders each fold and reports its real size, or passthrough
  where the fold would not clear its floor — which for diffs is nearly
  always, at 2-6% on real `git show` output. Nothing here is an assumed
  ratio any more; `method: :ratio` survives in the type for rows derived
  before the families shipped.

  ## The report

  `report/2` walks the window's `tool_result` and `web_search_tool_result`
  blocks with retained content, estimates each distinct block **once**, and
  counts every request that re-sent it — the saving applies on every re-send.
  Savings convert to tokens at the block type's chars-per-token, and are
  weighted a second time by the frozen floor: an occurrence inside the
  provider's cached prefix (`message_index` below the request's
  `frozen_floor_message_index`) would have been billed at the cache-read tier,
  so its saving is worth the request's own cache-read price over its own
  uncached-input price (`Ixway.Pricing.TierRates.cache_read_ratio/1`, from the
  request's recorded line items: 0.1 on some models, 0.05 on others). A
  request whose ratio is unknown (no cost lines, either meter unbilled)
  contributes nothing to the weighted figure; its cached re-sends are counted
  in `tier_weight_unknown_resends` instead of being given a made-up constant.
  Slices follow the row's `unpriced` flag — on an UNPRICED leg a token saved is
  worth $0 and only capacity matters, and the ratio is normally unknown.

  Blocks whose content was never retained, or has since been forgotten, are
  counted in `omitted` rather than silently skipped: an estimate over a
  partially-captured corpus has to say so.
  """

  import Ecto.Query

  alias Ixway.Observe.{ContentBlock, RequestRecord, TokenEstimate}
  alias Ixway.Pricing.TierRates
  alias Ixway.Repo
  alias Ixway.Shape.Classify
  alias Ixway.Shape.Families.{Compaction, Diff, Log, Search}

  @min_bytes 512
  @min_tokens 50

  @tool_result_types ["tool_result", "web_search_tool_result"]
  # Families whose lossless fold has shipped: estimated by rendering it.
  @folds %{search: Search, diff: Diff, log: Log}

  @type family :: Classify.family()

  @type estimate :: %{
          family: family(),
          bytes_before: non_neg_integer(),
          bytes_after: non_neg_integer(),
          method: :measured | :ratio | :passthrough
        }

  @type family_totals :: %{
          blocks: non_neg_integer(),
          resends: non_neg_integer(),
          bytes_before: non_neg_integer(),
          bytes_after: non_neg_integer()
        }

  @type slice :: %{
          slice: :priced | :unpriced,
          blocks: non_neg_integer(),
          eligible_blocks: non_neg_integer(),
          resends: non_neg_integer(),
          bytes_before: non_neg_integer(),
          bytes_after: non_neg_integer(),
          tokens_saved_estimate: non_neg_integer(),
          tokens_saved_tier_weighted: non_neg_integer(),
          tier_weight_unknown_resends: non_neg_integer(),
          families: %{family() => family_totals()}
        }

  @type report :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          slices: [slice()],
          omitted: non_neg_integer()
        }

  ## Detection

  @doc """
  The compressor family a tool result's text belongs to.

  The grammar itself is `Ixway.Shape.Classify` — it moved there when request shaping
  put it on the request path, because this module reaches `Repo` and that one
  must not. Verdicts are unchanged, and the pinned corpus in this module's
  own tests is what says so.
  """
  @spec family(content :: binary()) :: family()
  defdelegate family(content), to: Classify

  ## Floors

  @doc """
  Headroom's floors: at least #{@min_bytes} bytes **and** at least
  #{@min_tokens} estimated tokens. Below either, compression costs more than
  it saves.
  """
  @spec eligible?(
          block :: %{
            required(:byte_len) => non_neg_integer(),
            required(:block_type) => String.t(),
            required(:char_len) => non_neg_integer()
          }
        ) :: boolean()
  def eligible?(%{byte_len: byte_len} = block) do
    byte_len >= @min_bytes and TokenEstimate.tokens(block) >= @min_tokens
  end

  ## Estimation

  @doc """
  What one block's family would leave of it.

  `:measured` is a real rendering; `:ratio` is an assumed per-family figure
  (see the moduledoc); `:passthrough` leaves the bytes alone.
  """
  @spec estimate(content :: binary()) :: estimate()
  def estimate(content) when is_binary(content) do
    bytes = byte_size(content)

    case Classify.detect(content) do
      {:json_array, rows} ->
        measured(rows, bytes)

      {family, _decoded} when is_map_key(@folds, family) ->
        folded(family, @folds[family], content, bytes)

      {family, _decoded} ->
        passthrough(family, bytes)
    end
  end

  defp measured(rows, bytes) do
    case Compaction.fold(rows, bytes) do
      {:ok, compacted} ->
        %{
          family: :json_array,
          bytes_before: bytes,
          bytes_after: byte_size(compacted),
          method: :measured
        }

      :skip ->
        passthrough(:json_array, bytes)
    end
  end

  # A shipped text fold, rendered: the same floors the family applies on the
  # request path, so the projected column and the shaper agree block by block.
  defp folded(family, module, content, bytes) do
    case module.fold(content) do
      {:ok, folded} ->
        %{family: family, bytes_before: bytes, bytes_after: byte_size(folded), method: :measured}

      :skip ->
        passthrough(family, bytes)
    end
  end

  defp passthrough(family, bytes) do
    %{family: family, bytes_before: bytes, bytes_after: bytes, method: :passthrough}
  end

  ## Lossless schema compaction

  @doc """
  Renders uniform maps as a `[N]{key:type,...}` header (keys sorted) and one
  CSV row per element, values in key order. Delegates to
  `Ixway.Shape.Families.Compaction.compact/1`, the family that applies this
  fold on the request path.
  """
  @spec compact(rows :: [map()]) :: binary()
  defdelegate compact(rows), to: Compaction

  @doc """
  The inverse of `compact/1`: the original list of maps, or `:error` when the
  text is not a rendering the family produced.
  """
  @spec decompact(binary()) :: {:ok, [map()]} | :error
  defdelegate decompact(binary), to: Compaction

  ## Reporting

  @doc """
  The would-compress estimate over a window, per traffic slice.

  Two passes, neither holding the window's content at once: the distinct
  tool-result blocks are streamed and estimated one at a time into a memo
  keyed by hash, then a grouped query counts each block's occurrences per
  slice and per side of the frozen floor. A slice's `bytes_before`,
  `bytes_after`, and `resends` cover its eligible blocks, and `families`
  partitions exactly those, so the totals are conserved against the blocks
  they summarize.
  """
  @spec report(from :: DateTime.t(), to :: DateTime.t()) :: report()
  def report(%DateTime{} = from, %DateTime{} = to) do
    {memo, omitted} = estimates(from, to)
    ratios = cache_read_ratios(from, to)

    slices =
      from
      |> occurrences(to)
      |> Enum.group_by(fn {hash, unpriced, _cached?, _request_id, _n} -> {hash, unpriced} end)
      |> Enum.reduce(%{priced: empty_slice(:priced), unpriced: empty_slice(:unpriced)}, fn
        {{hash, unpriced}, groups}, slices ->
          key = if unpriced, do: :unpriced, else: :priced
          Map.update!(slices, key, &add_block(&1, Map.get(memo, hash), counts(groups, ratios)))
      end)

    %{
      from: from,
      to: to,
      slices: [finish_slice(slices.priced), finish_slice(slices.unpriced)],
      omitted: omitted
    }
  end

  # `hash => :ineligible | {block_type, estimate}` for every retained block in
  # the window, plus the count of blocks whose content is not there to read.
  defp estimates(from, to) do
    {:ok, result} =
      Repo.transaction(fn ->
        from
        |> distinct_blocks(to)
        |> Repo.stream(max_rows: 200)
        |> Enum.reduce({%{}, 0}, &remember/2)
      end)

    result
  end

  defp remember(block, {memo, omitted}) do
    case memoize(block) do
      :omitted -> {memo, omitted + 1}
      entry -> {Map.put(memo, block.hash, entry), omitted}
    end
  end

  defp memoize(%{content_omitted: true}), do: :omitted
  defp memoize(%{content: nil}), do: :omitted

  defp memoize(block) do
    if eligible?(block),
      do: {block.block_type, block.content |> tool_text() |> estimate()},
      else: :ineligible
  end

  # The stored content is the canonical block — `{"type":"tool_result",
  # "content":[...]}` — and the compressor sees the tool's output, not the
  # envelope. Text parts join; anything else (web search results, images)
  # is taken as the JSON the provider would tokenize.
  defp tool_text(content) do
    case Jason.decode(content) do
      {:ok, %{"content" => parts}} when is_list(parts) -> join_parts(parts)
      {:ok, %{"content" => text}} when is_binary(text) -> text
      {:ok, _canonical} -> ""
      {:error, _reason} -> content
    end
  end

  defp join_parts(parts) do
    if Enum.all?(parts, &match?(%{"type" => "text", "text" => text} when is_binary(text), &1)),
      do: Enum.map_join(parts, "\n", & &1["text"]),
      else: Jason.encode!(parts)
  end

  # Both read the input reconstruction (ADR-0146): every block each request
  # in the window sent, not only what it stored beyond its base — the
  # occurrence count is per send.
  defp distinct_blocks(from, to) do
    from c in ContentBlock,
      join: rb in "request_input_blocks",
      on: rb.block_hash == c.hash,
      join: r in RequestRecord,
      on: r.id == rb.gateway_request_id,
      where: r.requested_at >= ^from and r.requested_at < ^to,
      where: c.block_type in ^@tool_result_types,
      distinct: c.hash,
      select: %{
        hash: c.hash,
        block_type: c.block_type,
        byte_len: c.byte_len,
        char_len: c.char_len,
        content: c.content,
        content_omitted: c.content_omitted
      }
  end

  # `request_id => cache-read/uncached-input price ratio` for requests in the
  # window that froze a prefix and whose recorded line items give a ratio.
  # A request absent from the map has an unknown ratio.
  defp cache_read_ratios(from, to) do
    {:ok, ratios} =
      Repo.transaction(fn ->
        Repo.stream(
          from(r in RequestRecord,
            where: r.requested_at >= ^from and r.requested_at < ^to,
            where: not is_nil(r.frozen_floor_message_index),
            select: {r.id, r.cost_line_items, r.usage}
          ),
          max_rows: 500
        )
        |> Enum.reduce(%{}, &remember_ratio/2)
      end)

    ratios
  end

  defp remember_ratio({id, line_items, usage}, acc) do
    case line_items |> TierRates.build(usage) |> TierRates.cache_read_ratio() do
      {:ok, ratio} -> Map.put(acc, id, Decimal.to_float(ratio))
      :unknown -> acc
    end
  end

  # `{hash, unpriced?, cached?, request_id, occurrences}` — cached when the
  # occurrence sat below the request's frozen floor. A request without a floor
  # froze nothing. Only cached occurrences are split per request (the weight is
  # the request's own); the rest carry a nil request id.
  defp occurrences(from, to) do
    Repo.all(
      from rb in "request_input_blocks",
        join: r in RequestRecord,
        on: r.id == rb.gateway_request_id,
        join: c in ContentBlock,
        on: c.hash == rb.block_hash,
        where: r.requested_at >= ^from and r.requested_at < ^to,
        where: c.block_type in ^@tool_result_types,
        group_by: [
          rb.block_hash,
          r.unpriced,
          fragment("coalesce(? < ?, false)", rb.message_index, r.frozen_floor_message_index),
          fragment(
            "case when coalesce(? < ?, false) then ? end",
            rb.message_index,
            r.frozen_floor_message_index,
            r.id
          )
        ],
        select:
          {rb.block_hash, r.unpriced,
           fragment("coalesce(? < ?, false)", rb.message_index, r.frozen_floor_message_index),
           type(
             fragment(
               "case when coalesce(? < ?, false) then ? end",
               rb.message_index,
               r.frozen_floor_message_index,
               r.id
             ),
             Ecto.UUID
           ), count()}
    )
  end

  # `{resends, cached_resends, weight_sum, unknown_resends}`: `weight_sum` is
  # the cached resends of requests with a known ratio, each at its own ratio;
  # `unknown_resends` are cached resends whose request has none.
  defp counts(groups, ratios) do
    Enum.reduce(groups, {0, 0, 0.0, 0}, fn
      {_hash, _unpriced, false, _id, n}, {total, cached, weight, unknown} ->
        {total + n, cached, weight, unknown}

      {_hash, _unpriced, true, id, n}, {total, cached, weight, unknown} ->
        case request_ratio(ratios, id) do
          {:ok, ratio} -> {total + n, cached + n, weight + n * ratio, unknown}
          :unknown -> {total + n, cached + n, weight, unknown + n}
        end
    end)
  end

  defp request_ratio(ratios, id) do
    case Map.fetch(ratios, id) do
      {:ok, ratio} -> {:ok, ratio}
      :error -> :unknown
    end
  end

  defp empty_slice(name) do
    %{
      slice: name,
      blocks: 0,
      eligible_blocks: 0,
      resends: 0,
      bytes_before: 0,
      bytes_after: 0,
      tokens_saved_estimate: 0.0,
      tokens_saved_tier_weighted: 0.0,
      tier_weight_unknown_resends: 0,
      families: %{}
    }
  end

  # Omitted blocks are counted once, above, and never reach here.
  defp add_block(slice, nil, _counts), do: slice
  defp add_block(slice, :ineligible, _counts), do: %{slice | blocks: slice.blocks + 1}

  defp add_block(slice, {block_type, estimate}, {total, cached, weight, unknown}) do
    saved_bytes = estimate.bytes_before - estimate.bytes_after
    saved_tokens = saved_bytes / TokenEstimate.chars_per_token(block_type)

    %{
      slice
      | blocks: slice.blocks + 1,
        eligible_blocks: slice.eligible_blocks + 1,
        resends: slice.resends + total,
        bytes_before: slice.bytes_before + estimate.bytes_before * total,
        bytes_after: slice.bytes_after + estimate.bytes_after * total,
        tokens_saved_estimate: slice.tokens_saved_estimate + saved_tokens * total,
        tokens_saved_tier_weighted:
          slice.tokens_saved_tier_weighted +
            saved_tokens * (total - cached + weight),
        tier_weight_unknown_resends: slice.tier_weight_unknown_resends + unknown,
        families:
          Map.update(
            slice.families,
            estimate.family,
            family_totals(estimate, total),
            &family_totals(&1, estimate, total)
          )
    }
  end

  defp family_totals(estimate, total) do
    family_totals(%{blocks: 0, resends: 0, bytes_before: 0, bytes_after: 0}, estimate, total)
  end

  defp family_totals(totals, estimate, total) do
    %{
      totals
      | blocks: totals.blocks + 1,
        resends: totals.resends + total,
        bytes_before: totals.bytes_before + estimate.bytes_before * total,
        bytes_after: totals.bytes_after + estimate.bytes_after * total
    }
  end

  defp finish_slice(slice) do
    %{
      slice
      | tokens_saved_estimate: round(slice.tokens_saved_estimate),
        tokens_saved_tier_weighted: round(slice.tokens_saved_tier_weighted)
    }
  end
end
