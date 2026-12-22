defmodule Ixway.Observe.ShapeSavings do
  @moduledoc """
  What request shaping (`Ixway.Shape`) saved on each shaped request, measured
  per block and derived off the settlement path — the request-shaping savings figure.

  Settlement records *which* blocks shaping changed and their byte sizes
  (`shape_detail["blocks"]`); this step turns that into tokens and dollars.
  It is an `Ixway.Observe.Derive` step, so it re-runs over history with
  `mix ixway.reingest` and converges: every column it writes is computed from
  rows it does not own, plus a memo that only ever grows.

  ## Tokens: measured where allowed, estimated and labeled where not

  Per shaped block, `tokens_before` and `tokens_after` come from one of two
  places, and the block says which:

  * **measured** — ADR-0028's isolated anchor differencing against the
    provider's `count_tokens`: `tokens(c) = C(anchor + c) − C(anchor)` for the
    block's original bytes and for its shaped bytes, memoized in
    `token_measurements` under `(content_hash, tokenizer_family)` where the
    hash is the SHA-256 of the block's **wire bytes** — the same identity
    `Ixway.Shape` memoizes verdicts by, and not a content block, since the
    shaped form is never one. A tool_result from turn 3 is re-sent on every
    later turn, so a block costs two counting calls ever and every
    subsequent turn's figure is arithmetic. The anchor is memoized the same
    way (protocol `anchor`), so a model's steady state is zero calls per
    derive. Failures are memoized too (`isolated-failed`) and never retried.
  * **estimated** — the chars-per-token rule
    (`Ixway.Observe.TokenEstimate`) over the same bytes. With raw capture
    off there are no bytes, and the estimate runs over the byte counts
    settlement recorded instead; the row's `savings.basis` says so.

  A block is measured only when *both* its forms measured; a measured
  original differenced against an estimated replacement would be neither.
  The row's `shape_savings_method` is `measured` when every block measured,
  `estimated` when none did, `mixed` otherwise.

  The counting call is an upstream request the client never made, and under
  `client_passthrough` it would ride their credential and quota. So it is
  **opt-in twice**: the `shaping.measure_savings` setting
  (`IXWAY_SHAPING_MEASURE_SAVINGS`, falling back to
  `config :ixway, Ixway.Shape, measure_savings:`; off by default), and
  an Anthropic-dialect backend that declares `supports_count_tokens` and
  holds credentials of its own — the same eligibility `mix ixway.enrich`
  applies. Without both, nothing is called and every block is an estimate.

  ## Dollars: tier-aware, and approximate where the tier is unknown

  A block the provider already held in its prompt cache would have cost the
  `cache_read` rate, roughly a tenth of fresh `input`. Cache truth's
  `frozen_floor_message_index` says how many leading messages were cached,
  so a block at a lower message index prices at `cache_read` and every other
  at `input`, from the row's own model, backend and `requested_at` through
  the pricing table's effective-dated rate lookup. Where the floor is unknown every block
  prices at `input` and the detail marks the tier basis `approximate`.
  `shape_usd_saved` is NULL — never zero — when the row is unpriced or the
  table has no rate for a tier it needs.

  Both figures are diagnostics on the row and in the insight views. Neither
  is an invoice line: ADR-0009 re-prices *actual* usage on both legs, so
  lowering usage cannot reach the ledger's savings number, and it should
  not: compression lowers the baseline and the actual leg alike. The rollups
  here are proof of value, labeled by how they were obtained.
  """

  import Ecto.Query

  alias Ixway.Dialect.Anthropic
  alias Ixway.Gateway.{Backend, Key, Registry}

  alias Ixway.Observe.{
    CaptureBody,
    Enrich,
    RawCapture,
    RequestRecord,
    TokenEstimate,
    TokenMeasurement
  }

  alias Ixway.Operator.Settings
  alias Ixway.Outbound
  alias Ixway.Pricing.Table
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo
  alias Ixway.Shape.Splicer

  @block_type "tool_result"
  @anchor_message %{"role" => "user", "content" => "x"}
  @methods ~w(measured estimated mixed)

  @typedoc "A `count_tokens` endpoint with credentials of its own; `req_opts` is for tests."
  @type endpoint :: %{
          required(:url) => String.t(),
          required(:headers) => list(),
          optional(:req_opts) => keyword()
        }

  @typedoc "One rollup row: a family, key or session and what shaping saved there."
  @type rollup_row :: %{
          value: String.t() | nil,
          label: String.t(),
          requests: non_neg_integer(),
          blocks: non_neg_integer(),
          tokens_saved: integer(),
          measured_tokens: integer(),
          estimated_tokens: integer(),
          usd_saved: Decimal.t() | nil,
          unpriced_blocks: non_neg_integer()
        }

  @doc "The closed list of row-level methods; the audit rejects anything else."
  @spec methods() :: [String.t()]
  def methods, do: @methods

  @doc "Whether the operator opted into the counting call."
  @spec measure_savings?() :: boolean()
  def measure_savings? do
    Settings.value!("shaping.measure_savings") == true
  end

  @doc """
  The `count_tokens` endpoint measurement may call, or `:error` when it may
  not: the opt-in is off, or no configured backend speaks the Anthropic
  dialect, declares `supports_count_tokens` and holds its own credentials.
  `client_passthrough` never qualifies — the gateway holds no key of its own
  there.
  """
  @spec endpoint() :: {:ok, endpoint()} | :error
  def endpoint do
    if measure_savings?() do
      Enum.find_value(Registry.backends(), :error, &own_count_tokens_endpoint/1)
    else
      :error
    end
  end

  defp own_count_tokens_endpoint(%Backend{dialect: :anthropic, supports_count_tokens: true} = b) do
    case Backend.resolve_auth(b) do
      {:headers, headers} ->
        {:ok,
         %{
           url: b.base_url <> Anthropic.upstream_path(:count_tokens),
           headers:
             headers ++
               [{"anthropic-version", "2023-06-01"}, {"content-type", "application/json"}],
           req_opts: []
         }}

      _client_or_missing ->
        nil
    end
  end

  defp own_count_tokens_endpoint(_backend), do: nil

  ## Derivation

  @doc """
  Derives and stores one shaped request's savings. Called by
  `Ixway.Observe.Derive` after cache truth (it reads the frozen floor), and
  a no-op for any row shaping did not change.

  `endpoint: {:ok, endpoint} | :error` overrides `endpoint/0`, for tests.
  """
  @spec compute(request_id :: binary(), opts :: keyword()) :: :ok
  def compute(request_id, opts \\ []) do
    case load(request_id) do
      %{blocks: [_first | _rest]} = request ->
        endpoint = Keyword.get_lazy(opts, :endpoint, &endpoint/0)
        derive(request, endpoint)

      _not_shaped ->
        :ok
    end
  end

  defp derive(request, endpoint) do
    {bytes, basis} = block_bytes(request.id)

    measurer = %{
      endpoint: endpoint_or_nil(endpoint, request.model),
      model: request.model,
      family: Enrich.tokenizer_family(request.model),
      anchor: nil
    }

    {counted, _measurer} = Enum.map_reduce(request.blocks, measurer, &count_block(&1, bytes, &2))

    {priced, pricing, usd} = price(counted, request)
    tokens_saved = Enum.sum(Enum.map(priced, &(&1["tokens_before"] - &1["tokens_after"])))

    savings = %{
      "basis" => basis,
      "tier_basis" => if(is_integer(request.floor), do: "frozen_floor", else: "approximate"),
      "pricing" => pricing
    }

    Repo.update_all(
      from(r in RequestRecord, where: r.id == ^request.id),
      set: [
        shape_tokens_saved: tokens_saved,
        shape_savings_method: row_method(priced),
        shape_usd_saved: usd,
        shape_detail: request.detail |> Map.put("blocks", priced) |> Map.put("savings", savings)
      ]
    )

    :ok
  end

  defp endpoint_or_nil({:ok, endpoint}, model) when is_binary(model), do: endpoint
  defp endpoint_or_nil(_no_endpoint_or_model, _model), do: nil

  defp row_method(blocks) do
    case Enum.split_with(blocks, &(&1["method"] == "measured")) do
      {_measured, []} -> "measured"
      {[], _estimated} -> "estimated"
      _both -> "mixed"
    end
  end

  defp load(request_id) do
    Repo.one(
      from r in RequestRecord,
        where: r.id == ^request_id and r.shape_outcome == "shaped",
        select: %{
          id: r.id,
          detail: r.shape_detail,
          blocks: fragment("coalesce(?->'blocks', '[]'::jsonb)", r.shape_detail),
          model: r.resolved_model,
          backend_id: r.backend_id,
          requested_at: r.requested_at,
          unpriced: r.unpriced,
          floor: r.frozen_floor_message_index
        }
    )
  end

  # The block's original bytes from the client's body and its shaped bytes
  # from the forwarded one, at the same `(message_index, block_index)` —
  # shaping never adds or removes a block, so the two scans address alike.
  # `nil` when capture is off or either body will not scan; the estimate
  # then runs over settlement's byte counts.
  defp block_bytes(request_id) do
    capture =
      Repo.one(
        from c in RawCapture,
          where: c.gateway_request_id == ^request_id,
          where: not is_nil(c.request_body) or not is_nil(c.request_chunks),
          where: not is_nil(c.forwarded_body) or not is_nil(c.forwarded_chunks),
          select:
            map(c, [
              :request_body,
              :request_chunks,
              :request_sha256,
              :forwarded_body,
              :forwarded_chunks,
              :forwarded_sha256
            ])
      )

    # The splicer reads byte offsets, so this is the reader ADR-0144's
    # byte-exact reassembly is for.
    with %{} <- capture,
         forwarded_body when is_binary(forwarded_body) <- CaptureBody.forwarded_body(capture),
         request_body when is_binary(request_body) <- CaptureBody.request_body(capture),
         {:ok, before} <- Splicer.scan(request_body),
         {:ok, shaped} <- Splicer.scan(forwarded_body) do
      {%{before: index_spans(request_body, before), after: index_spans(forwarded_body, shaped)},
       "capture"}
    else
      _no_bytes -> {nil, "shape_detail"}
    end
  end

  defp index_spans(body, spans) do
    Map.new(spans, &{{&1.message_index, &1.block_index}, Splicer.slice(body, &1)})
  end

  # One block's two counts. Measured only when both forms measured; a
  # measured original against an estimated replacement is neither.
  defp count_block(block, bytes, measurer) do
    address = {block["message_index"], block["block_index"]}

    case bytes && {bytes.before[address], bytes.after[address]} do
      {before_bytes, after_bytes} when is_binary(before_bytes) and is_binary(after_bytes) ->
        {before_count, measurer} = count(before_bytes, measurer)
        {after_count, measurer} = count(after_bytes, measurer)

        {tokens_before, tokens_after, method} =
          case {before_count, after_count} do
            {{:measured, b}, {:measured, a}} -> {b, a, "measured"}
            _either_estimated -> {estimate(before_bytes), estimate(after_bytes), "estimated"}
          end

        {enrich(block, tokens_before, tokens_after, method), measurer}

      _no_capture ->
        {enrich(
           block,
           estimate_chars(block["bytes_before"]),
           estimate_chars(block["bytes_after"]),
           "estimated"
         ), measurer}
    end
  end

  defp enrich(block, tokens_before, tokens_after, method) do
    Map.merge(block, %{
      "tokens_before" => tokens_before,
      "tokens_after" => tokens_after,
      "method" => method
    })
  end

  defp estimate(bytes) do
    chars = if String.valid?(bytes), do: String.length(bytes), else: byte_size(bytes)
    estimate_chars(chars)
  end

  defp estimate_chars(chars) when is_integer(chars),
    do: TokenEstimate.tokens(%{block_type: @block_type, char_len: chars})

  defp estimate_chars(_unknown), do: 0

  ## Measurement — the memo first, the endpoint only for a block never seen

  defp count(_bytes, %{endpoint: nil} = measurer), do: {:estimate, measurer}

  defp count(bytes, measurer) do
    hash = :crypto.hash(:sha256, bytes)

    case memoized(hash, measurer.family, ["isolated", "isolated-failed"]) do
      {:ok, tokens} -> {{:measured, tokens}, measurer}
      :failed -> {:estimate, measurer}
      :none -> measure(bytes, hash, measurer)
    end
  end

  defp memoized(hash, family, protocols) do
    Repo.one(
      from m in TokenMeasurement,
        where: m.content_hash == ^hash and m.tokenizer_family == ^family,
        where: m.protocol in ^protocols,
        order_by: [desc: m.tokens],
        limit: 1,
        select: m.tokens
    )
    |> case do
      nil -> :none
      tokens when tokens >= 0 -> {:ok, tokens}
      _failed -> :failed
    end
  end

  defp measure(bytes, hash, measurer) do
    with {:ok, anchor, measurer} <- anchor(measurer),
         {:ok, value} <- Jason.decode(bytes),
         {:ok, with_component} <- post(component_body(measurer.model, value), measurer.endpoint) do
      tokens = max(with_component - anchor, 0)
      record(hash, measurer, "isolated", tokens)
      {{:measured, tokens}, measurer}
    else
      # A body the endpoint refuses will be refused next time too; memoize
      # the failure so the block is never sent again (ADR-0028).
      {:error, :rejected} ->
        record(hash, measurer, "isolated-failed", -1)
        {:estimate, measurer}

      # Bytes that are not JSON cannot be sent at all — nothing transient.
      {:error, %Jason.DecodeError{}} ->
        record(hash, measurer, "isolated-failed", -1)
        {:estimate, measurer}

      # Transient (rate limit, network, 5xx): estimate now, left unmemoized
      # so a later derive measures it.
      {:error, _transient} ->
        {:estimate, %{measurer | anchor: measurer.anchor || :error}}
    end
  end

  # The anchor depends on nothing but the model, so it is memoized like a
  # block (protocol `anchor`, keyed by the hash of its own body): the steady
  # state for a model is zero counting calls per derive, not one. A failed
  # anchor is remembered for this derive only; the next one tries again.
  defp anchor(%{anchor: anchor} = measurer) when is_integer(anchor), do: {:ok, anchor, measurer}
  defp anchor(%{anchor: :error}), do: {:error, :anchor}

  defp anchor(%{anchor: nil} = measurer) do
    body = %{"model" => measurer.model, "messages" => [@anchor_message]}
    hash = :crypto.hash(:sha256, Jason.encode!(body))

    with :none <- memoized(hash, measurer.family, ["anchor"]),
         {:ok, anchor} <- post(body, measurer.endpoint) do
      record(hash, measurer, "anchor", anchor)
      {:ok, anchor, %{measurer | anchor: anchor}}
    else
      {:ok, anchor} -> {:ok, anchor, %{measurer | anchor: anchor}}
      _failed_or_error -> {:error, :anchor}
    end
  end

  # The content value as a user message after the anchor: a string-form
  # tool_result is a text turn, an array-form one is its own content blocks.
  # Consecutive user turns are combined by the provider, and the wrapper's
  # own tokens cancel in the before-minus-after difference.
  defp component_body(model, value) do
    %{
      "model" => model,
      "messages" => [@anchor_message, %{"role" => "user", "content" => value}]
    }
  end

  defp post(body, endpoint) do
    options =
      Keyword.merge(
        Outbound.options(1_048_576) ++
          [url: endpoint.url, json: body, headers: endpoint.headers, retry: false],
        Map.get(endpoint, :req_opts, [])
      )

    case options |> Req.post() |> Outbound.finish() do
      {:ok, %Req.Response{status: 200, body: %{"input_tokens" => tokens}}}
      when is_integer(tokens) ->
        {:ok, tokens}

      {:ok, %Req.Response{status: 400}} ->
        {:error, :rejected}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp record(hash, measurer, protocol, tokens) do
    Repo.insert_all(
      TokenMeasurement,
      [
        %{
          content_hash: hash,
          tokenizer_family: measurer.family,
          protocol: protocol,
          tokens: tokens,
          model: measurer.model,
          measured_at: DateTime.utc_now()
        }
      ],
      on_conflict: :nothing
    )

    :ok
  end

  ## Pricing — tier-aware, NULL rather than zero when it cannot be

  # The tier is recorded on every block, priced or not: which blocks sat in
  # the cached prefix is a fact about the request, and it outlives a price
  # table that gains the rate later.
  defp price(blocks, request) do
    tiered = Enum.map(blocks, &put_tier(&1, tier(&1, request.floor), nil))
    tiers = tiered |> Enum.map(& &1["tier"]) |> Enum.uniq()

    rates =
      Map.new(tiers, fn tier ->
        {tier, rate(request.model, tier, request.requested_at, request.backend_id)}
      end)

    cond do
      request.unpriced ->
        {tiered, "unpriced", nil}

      Enum.any?(rates, &match?({_tier, :unpriced}, &1)) ->
        {tiered, "no_rate", nil}

      true ->
        priced(tiered, rates)
    end
  end

  defp priced(tiered, rates) do
    priced =
      Enum.map(tiered, fn block ->
        saved = block["tokens_before"] - block["tokens_after"]
        {:ok, per_million} = rates[block["tier"]]
        Map.put(block, "usd", saved |> usd(per_million) |> Decimal.to_string(:normal))
      end)

    total = Enum.reduce(priced, Decimal.new(0), &Decimal.add(&2, Decimal.new(&1["usd"])))
    {priced, "priced", total}
  end

  defp put_tier(block, tier, usd), do: block |> Map.put("tier", tier) |> Map.put("usd", usd)

  # Messages strictly before the frozen floor were already held by the
  # cache; a block there would have been a cache read.
  defp tier(%{"message_index" => index}, floor) when is_integer(floor) and index < floor,
    do: "cache_read"

  defp tier(_block, _floor), do: "input"

  defp rate(model, tier, at, backend_id) when is_binary(model) do
    case Table.resolve(model, tier, at, backend_id) do
      {:ok, %{usd_per_million: per_million}} -> {:ok, per_million}
      :unpriced -> :unpriced
    end
  end

  defp rate(_no_model, _tier, _at, _backend_id), do: :unpriced

  defp usd(tokens, per_million) do
    tokens |> Decimal.new() |> Decimal.mult(per_million) |> Decimal.div(1_000_000)
  end

  ## Rollups

  @doc """
  What shaping saved since `since`, by compressor family, virtual key or
  derived session — tokens with the measured/estimated split, and dollars
  over the blocks that priced (`unpriced_blocks` counts the rest, so a
  partial dollar figure is never read as a total).

  `opts[:filter]` is `/savings`'s `Ixway.Query.Filter`; its clauses narrow
  the rows (over the `:request` and `:key` bindings), its window is the
  caller's `since`. `since` may be `nil` for an open window.
  """
  @spec rollup(since :: DateTime.t() | nil, by :: :family | :key | :session, opts :: keyword()) ::
          [rollup_row()]
  def rollup(since, by, opts \\ []) when by in [:family, :key, :session] do
    since
    |> rollup_query(by, Keyword.get(opts, :filter))
    |> Repo.all()
    |> Enum.map(&finish_row/1)
    |> label(by)
    |> Enum.sort_by(&(-&1.tokens_saved))
  end

  @doc """
  The `shape_family` dimension as a clause over the `:request` binding: a
  request one of whose shaped blocks — the same `shape_detail` blocks
  `rollup/3` unnests — the named family compressed. The same two row
  predicates as the rollup, so a family row on `/savings` drills to exactly
  the requests it counted; `exists` is "was shaped at all". Named by
  `Ixway.Query.Bindings` for the ledger page.
  """
  @spec shape_family_clause(
          binding :: atom(),
          field :: :shape_family,
          op :: atom(),
          value :: term()
        ) :: Ecto.Query.dynamic_expr()
  def shape_family_clause(_binding, :shape_family, :eq, value), do: family_in([value])
  def shape_family_clause(_binding, :shape_family, :in, values), do: family_in(values)

  def shape_family_clause(_binding, :shape_family, :neq, value),
    do: dynamic(not (^family_in([value])))

  def shape_family_clause(_binding, :shape_family, :nin, values),
    do: dynamic(not (^family_in(values)))

  def shape_family_clause(_binding, :shape_family, :exists, true), do: shaped()
  def shape_family_clause(_binding, :shape_family, :exists, false), do: dynamic(not (^shaped()))

  defp shaped,
    do: dynamic([request: r], r.shape_outcome == "shaped" and not is_nil(r.shape_tokens_saved))

  defp family_in(values) do
    dynamic(
      [request: r],
      ^shaped() and
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(?->'blocks', '[]'::jsonb)) b WHERE b->>'family' = ANY(?))",
          r.shape_detail,
          type(^values, {:array, :string})
        )
    )
  end

  defp rollup_query(since, by, filter) do
    since |> blocks_since() |> dimension(by) |> filter_clauses(filter)
  end

  defp filter_clauses(query, nil), do: query

  defp filter_clauses(query, %Filter{} = filter),
    do: Filter.Ecto.apply_clauses(query, filter, Bindings.get(:savings))

  # The dimension is a group_by and the matching select_merge: a dynamic
  # cannot sit inside a select map, so each is spelled out.
  defp dimension(query, :family) do
    query
    |> group_by([_r, b], fragment("?->>'family'", b))
    |> select_merge([_r, b], %{value: fragment("?->>'family'", b)})
  end

  defp dimension(query, :key) do
    query
    |> group_by([r, _b], r.virtual_key_id)
    |> select_merge([r, _b], %{value: type(r.virtual_key_id, Ecto.UUID)})
  end

  defp dimension(query, :session) do
    query
    |> group_by([r, _b], r.derived_session_id)
    |> select_merge([r, _b], %{value: type(r.derived_session_id, Ecto.UUID)})
  end

  defp blocks_since(since) do
    from(r in RequestRecord,
      as: :request,
      cross_join:
        b in fragment("jsonb_array_elements(coalesce(?->'blocks', '[]'::jsonb))", r.shape_detail),
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      where: r.shape_outcome == "shaped" and not is_nil(r.shape_tokens_saved),
      select: %{
        requests: count(r.id, :distinct),
        blocks: count(),
        tokens_saved:
          sum(fragment("(?->>'tokens_before')::bigint - (?->>'tokens_after')::bigint", b, b)),
        measured_tokens:
          sum(
            fragment(
              "case when ?->>'method' = 'measured' then (?->>'tokens_before')::bigint - (?->>'tokens_after')::bigint else 0 end",
              b,
              b,
              b
            )
          ),
        usd_saved: sum(fragment("(?->>'usd')::numeric", b)),
        unpriced_blocks: sum(fragment("case when ?->>'usd' is null then 1 else 0 end", b))
      }
    )
    |> then(fn q -> if since, do: where(q, [r], r.requested_at >= ^since), else: q end)
  end

  defp finish_row(row) do
    tokens = to_integer(row.tokens_saved)
    measured = to_integer(row.measured_tokens)

    %{
      value: row.value,
      label: row.value || "",
      requests: row.requests,
      blocks: row.blocks,
      tokens_saved: tokens,
      measured_tokens: measured,
      estimated_tokens: tokens - measured,
      usd_saved: row.usd_saved,
      unpriced_blocks: to_integer(row.unpriced_blocks)
    }
  end

  defp label(rows, :key) do
    ids = rows |> Enum.map(& &1.value) |> Enum.reject(&is_nil/1)

    names =
      if ids == [],
        do: %{},
        else: Repo.all(from k in Key, where: k.id in ^ids, select: {k.id, k.name}) |> Map.new()

    Enum.map(rows, fn row ->
      %{row | label: Map.get(names, row.value) || row.value || "unattributed"}
    end)
  end

  defp label(rows, :session),
    do: Enum.map(rows, fn row -> %{row | label: row.value || "no derived session"} end)

  defp label(rows, :family), do: rows

  ## Audit

  @doc """
  Conservation over the savings columns: a row's `shape_tokens_saved` is
  exactly Σ (before − after) over its blocks; `measured` only where every
  block measured and `estimated` only where none did; and
  `shape_usd_saved` is NULL exactly when the row is unpriced — or when the
  detail says the table had no rate for a tier, the one honest exception.
  Shaped rows the step has not reached yet are a note, not a finding.
  """
  @spec conservation_findings(since :: DateTime.t() | nil) :: [String.t() | {:note, String.t()}]
  def conservation_findings(since \\ nil) do
    counts = [
      {unbalanced(since),
       "shaped request(s) carry a tokens-saved total that is not the sum of their blocks"},
      {mislabeled(since), "shaped request(s) carry a savings method their blocks contradict"},
      {priced_unpriced(since),
       "unpriced request(s) carry a dollar saving — a number was invented"},
      {unpriced_priced(since), "priced request(s) have no dollar saving and no recorded reason"}
    ]

    findings = for {count, text} <- counts, count > 0, do: "#{count} #{text}"

    case pending(since) do
      0 ->
        findings

      pending ->
        findings ++
          [
            {:note,
             "#{pending} shaped request(s) have no savings measured yet — derivation pending, " <>
               "or settled before the step existed; `mix ixway.reingest --since` reaches them"}
          ]
    end
  end

  defp unbalanced(since) do
    Repo.aggregate(
      subquery(
        from r in scoped(since),
          cross_join:
            b in fragment(
              "jsonb_array_elements(coalesce(?->'blocks', '[]'::jsonb))",
              r.shape_detail
            ),
          where: not is_nil(r.shape_tokens_saved),
          group_by: [r.id, r.shape_tokens_saved],
          having:
            coalesce(
              sum(fragment("(?->>'tokens_before')::bigint - (?->>'tokens_after')::bigint", b, b)),
              0
            ) != r.shape_tokens_saved,
          select: r.id
      ),
      :count
    )
  end

  defp mislabeled(since) do
    Repo.aggregate(
      from(r in scoped(since),
        where: not is_nil(r.shape_savings_method),
        where:
          r.shape_savings_method not in ^@methods or
            (r.shape_savings_method == "measured" and
               fragment(
                 "exists (select 1 from jsonb_array_elements(coalesce(?->'blocks', '[]'::jsonb)) b where b->>'method' is distinct from 'measured')",
                 r.shape_detail
               )) or
            (r.shape_savings_method == "estimated" and
               fragment(
                 "exists (select 1 from jsonb_array_elements(coalesce(?->'blocks', '[]'::jsonb)) b where b->>'method' = 'measured')",
                 r.shape_detail
               ))
      ),
      :count
    )
  end

  defp priced_unpriced(since) do
    Repo.aggregate(
      from(r in scoped(since),
        where: not is_nil(r.shape_tokens_saved),
        where: r.unpriced and not is_nil(r.shape_usd_saved)
      ),
      :count
    )
  end

  defp unpriced_priced(since) do
    Repo.aggregate(
      from(r in scoped(since),
        where: not is_nil(r.shape_tokens_saved),
        where: not r.unpriced and is_nil(r.shape_usd_saved),
        where: fragment("?->'savings'->>'pricing'", r.shape_detail) != "no_rate"
      ),
      :count
    )
  end

  defp pending(since) do
    Repo.aggregate(
      from(r in scoped(since),
        where: r.shape_outcome == "shaped" and is_nil(r.shape_tokens_saved)
      ),
      :count
    )
  end

  defp scoped(nil), do: from(r in RequestRecord)
  defp scoped(since), do: from(r in RequestRecord, where: r.requested_at >= ^since)

  defp to_integer(nil), do: 0
  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
end
