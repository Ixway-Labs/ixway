defmodule Ixway.Observe.Enrich do
  @moduledoc """
  L2 `count_tokens` enrichment: free, exact token counts for the components
  that matter most, pinned non-destructively into existing attributions.

  Derivation deferred this and built the seam (`superseded_by`); ADR-0028
  closes it. The mechanism is isolated anchor differencing:

      tokens(component) = count(anchor + component) − count(anchor)

  against a fixed one-word anchor message, targeting only **high-reuse,
  stable** components — tool definitions and system text — whose split today
  is a character-length estimate (±30% on JSON-ish blocks). One measurement
  is memoized forever per `(content_hash, tokenizer_family)` and re-used
  across every session on the machine, which is what makes the steady-state
  cost of a new session approximately zero.

  ## Pinning renormalizes, and Σ never moves

  A measurement supersedes a block's estimate rows (`method: count_tokens`)
  and the *rest of each span's* estimate rows are re-apportioned over the
  remaining budget, so the span still sums exactly to what was billed —
  `billed = attributable + replay_cost` is untouched, and so are session
  totals, waste columns and the audit's conservation checks. Two cases
  refuse rather than bend the invariant: a span
  where the pins would overshoot the budget, and a span with no free rows
  left to absorb the difference. Both are skipped, estimates intact.

  ## The memo outlives the pins, so re-pinning is a first-class step

  Attribution replaces rows when the calculated base shares change.
  An unchanged derivation preserves its rows and pins; a changed budget,
  method, block set or agent replaces them. The *memo* survives that, and
  it is what stops the component being measured again — so without a re-pin
  path an enrichment would be destroyed by the very reingest a derivation-version
  bump prescribes, and the next run would truthfully report nothing to measure.
  `repin/1` closes that loop, and is also how a span derived *after* a
  measurement receives it, which is the cross-session re-use the memo exists
  for. `mix ixway.enrich` re-pins before it measures anything.

  ## What it needs, and where it cannot run

  Differencing needs the component's bytes, so only blocks with retained
  content are candidates — a no-capture deployment has nothing to enrich,
  by design rather than accident. The counting call needs a backend with
  its own credentials: under `client_passthrough` the gateway holds no key
  of its own, which is much of why this stayed deferred. `mix ixway.enrich`
  is the opt-in entry point.

  Families are never differenced across (`model_switch` reasoning): the
  memo is keyed by `tokenizer_family/1`, the model-name split.
  """

  import Ecto.Query

  alias Ixway.Observe.{Apportion, ContentBlock, TokenAttribution, TokenMeasurement}
  alias Ixway.Outbound
  alias Ixway.Repo

  # Generational rather than a list of names: the 5 line and later share a
  # tokenizer, and so do the late 4-series opus point releases. Enumerating
  # instead (`fable|mythos|sonnet-5`) silently dropped `opus-5` into the old
  # family, which does not fail — it pools an opus-5 span with a haiku-4-5
  # measurement and pins the result as exact, the `model_switch` error the
  # family key exists to prevent.
  @new_family ~r/(opus|sonnet|haiku)-[5-9]|opus-4-[7-9]|opus-4-\d{2}|fable|mythos/
  @anchor_message %{"role" => "user", "content" => "x"}

  # What a pin may replace, and what re-apportions around one. Both are
  # *estimates* of a block's share: `estimate` splits a span by a
  # chars-per-token average, `local_tokenizer` by a locally-run tokenizer
  # (ADR-0071). Neither is a number the provider agreed with, which is the
  # whole reason this module exists — so a locally-counted row is as much a
  # pin target as a character-counted one. Anything outside this list is
  # fixed: a measured count, a thinking zero, a repeat, an earlier pin.
  @estimated ~w(estimate local_tokenizer)

  @typedoc "One measurable component: a block under one tokenizer family."
  @type candidate :: %{
          hash: binary(),
          tokenizer_family: String.t(),
          block_type: String.t(),
          model: String.t(),
          estimated_tokens: non_neg_integer()
        }

  @doc "The tokenizer-family split, by model name."
  @spec tokenizer_family(model :: String.t() | nil) :: String.t()
  def tokenizer_family(model) when is_binary(model) do
    if Regex.match?(@new_family, model), do: "new", else: "old"
  end

  def tokenizer_family(_model), do: "old"

  @doc """
  The most valuable unmeasured components: retained tool definitions and
  system text with live estimate rows, largest estimated share first, minus
  anything already memoized — success or failure alike.
  """
  @spec candidates(limit :: pos_integer()) :: [candidate()]
  def candidates(limit \\ 50) do
    grouped = by_family(estimate_rows(:measurable))
    memoized = memoized(Enum.map(grouped, & &1.hash))

    grouped
    |> Enum.reject(&MapSet.member?(memoized, {&1.hash, &1.tokenizer_family}))
    |> Enum.sort_by(&(-&1.estimated_tokens))
    |> Enum.take(limit)
  end

  @doc """
  Memoized measurements that still have live estimate rows to pin, as
  `{candidate, tokens}`. Costs nothing: the count is already in hand.

  This is the other half of "memoized forever". When attribution's base
  shares change it replaces the rows and pins, while the memo that stops the
  component being re-measured survives. Without this path the enrichment is
  gone for good and the next run truthfully reports nothing to measure. The
  same read is what lets a span *derived after* the measurement receive it,
  which is the cross-session re-use the memo was built for.

  Bytes are not required here, unlike `candidates/1`: pinning needs the
  number, not the content, so a component measured before a retention sweep
  still pins after it.
  """
  @spec repinnable(limit :: pos_integer()) :: [{candidate(), non_neg_integer()}]
  def repinnable(limit \\ 500) do
    case measured() do
      none when map_size(none) == 0 -> []
      measured -> ranked_pins(measured, limit)
    end
  end

  defp ranked_pins(measured, limit) do
    hashes = measured |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    {:hashes, hashes}
    |> estimate_rows()
    |> by_family()
    |> Enum.flat_map(&pin_for(&1, measured))
    |> Enum.sort_by(fn {candidate, _tokens} -> -candidate.estimated_tokens end)
    |> Enum.take(limit)
  end

  # A block can hold live estimates under a family it was never measured in —
  # the same tool definition sent to an old-family and a new-family model.
  # Only the measured side is pinnable.
  defp pin_for(candidate, measured) do
    case Map.fetch(measured, {candidate.hash, candidate.tokenizer_family}) do
      {:ok, tokens} -> [{candidate, tokens}]
      :error -> []
    end
  end

  @doc """
  Pins every memoized measurement that has live estimate rows left, spending
  no API budget. Same Σ contract as `pin/2`: a span that cannot absorb the
  difference is skipped with its estimates intact.
  """
  @spec repin(limit :: pos_integer()) :: %{pinned: non_neg_integer(), skipped: non_neg_integer()}
  def repin(limit \\ 500) do
    repinnable(limit)
    |> pin_many()
  end

  # Live estimate rows, grouped per (block, model) so the family split can be
  # applied in Elixir — `tokenizer_family/1` is a model-name rule, not a
  # column.
  defp estimate_rows(scope) do
    from(a in TokenAttribution,
      join: r in "gateway_requests",
      on: r.id == type(a.gateway_request_id, :binary_id),
      join: c in ContentBlock,
      on: c.hash == a.block_hash,
      where: is_nil(a.superseded_by) and a.method in @estimated and a.direction == "input",
      group_by: [a.block_hash, r.resolved_model, c.block_type],
      select: %{
        hash: a.block_hash,
        model: r.resolved_model,
        block_type: c.block_type,
        tokens: type(coalesce(sum(a.tokens), 0), :integer)
      }
    )
    |> scope_estimates(scope)
    |> Repo.all()
  end

  defp scope_estimates(query, :measurable) do
    from [_a, _r, c] in query,
      where: c.content_omitted == false and not is_nil(c.content),
      where: c.block_type == "tool_def" or (c.section == "system" and c.block_type == "text")
  end

  defp scope_estimates(query, {:hashes, hashes}) do
    from [a, _r, _c] in query, where: a.block_hash in ^hashes
  end

  defp by_family(rows) do
    rows
    |> Enum.group_by(fn row -> {row.hash, tokenizer_family(row.model)} end)
    |> Enum.map(fn {{hash, family}, group} ->
      best = Enum.max_by(group, & &1.tokens)

      %{
        hash: hash,
        tokenizer_family: family,
        block_type: best.block_type,
        model: best.model,
        estimated_tokens: group |> Enum.map(& &1.tokens) |> Enum.sum()
      }
    end)
  end

  defp memoized([]), do: MapSet.new()

  defp memoized(hashes) do
    Repo.all(
      from m in TokenMeasurement,
        where: m.content_hash in ^hashes,
        select: {m.content_hash, m.tokenizer_family}
    )
    |> MapSet.new()
  end

  # Successful measurements only. A failure memo blocks re-measurement — it is
  # not a number, and `tokens: -1` pinned as `count_tokens` would be the
  # unpriced-is-not-zero failure at its most confident.
  defp measured do
    Repo.all(
      from m in TokenMeasurement,
        where: m.protocol == "isolated" and m.tokens >= 0,
        select: {m.content_hash, m.tokenizer_family, m.tokens}
    )
    |> Map.new(fn {hash, family, tokens} -> {{hash, family}, tokens} end)
  end

  @doc """
  Measures one candidate by isolated anchor differencing against a
  `count_tokens` endpoint (`%{url: ..., headers: ...}`).

  Returns `{:ok, tokens}`, `{:error, :rejected}` for a body the endpoint
  refuses (memoize as failed, never retry), `{:error, {:rate_limited,
  seconds}}` for a 429 (retry after waiting), or `{:error, term}` for
  anything else (transient — do not memoize).
  """
  @spec measure(candidate(), endpoint :: %{url: String.t(), headers: list()}, keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def measure(candidate, endpoint, req_opts \\ []) do
    # Content first: a body that cannot be read is rejected before either
    # counting call is spent on it.
    with {:ok, _component} <- component_body(candidate),
         {:ok, anchor} <- anchor(candidate.model, endpoint, req_opts) do
      measure(candidate, endpoint, req_opts, anchor)
    end
  end

  @doc """
  As `measure/3`, against an anchor count already taken for this model.

  The anchor body depends on nothing but the model, so re-counting it per
  candidate doubles the API spend of a run for an answer that cannot have
  changed. A caller measuring many components takes it once per model.
  """
  @spec measure(
          candidate(),
          endpoint :: %{url: String.t(), headers: list()},
          keyword(),
          integer()
        ) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def measure(candidate, endpoint, req_opts, anchor) do
    with {:ok, component} <- component_body(candidate),
         {:ok, with_component} <- count(component, endpoint, req_opts) do
      {:ok, max(with_component - anchor, 0)}
    end
  end

  @doc "The one-word anchor's token count under `model`."
  @spec anchor(model :: String.t() | nil, endpoint :: map(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def anchor(model, endpoint, req_opts \\ []) do
    count(anchor_body(model), endpoint, req_opts)
  end

  defp anchor_body(model) do
    %{"model" => model, "messages" => [@anchor_message]}
  end

  defp component_body(candidate) do
    content =
      Repo.one(from c in ContentBlock, where: c.hash == ^candidate.hash, select: c.content)

    case content && Jason.decode(content) do
      {:ok, decoded} -> {:ok, wrap(candidate, decoded)}
      # Content forgotten between candidacy and measurement, or bytes that
      # never were JSON — nothing to send, and nothing transient about it.
      _undecodable -> {:error, :rejected}
    end
  end

  defp wrap(%{block_type: "tool_def", model: model}, decoded) do
    %{"model" => model, "messages" => [@anchor_message], "tools" => [decoded]}
  end

  defp wrap(%{model: model}, decoded) do
    %{"model" => model, "messages" => [@anchor_message], "system" => [decoded]}
  end

  defp count(body, endpoint, req_opts) do
    options =
      Keyword.merge(
        Outbound.options(1_048_576) ++
          [url: endpoint.url, json: body, headers: endpoint.headers, retry: false],
        req_opts
      )

    case options |> Req.post() |> Outbound.finish() do
      {:ok, %Req.Response{status: 200, body: %{"input_tokens" => tokens}}}
      when is_integer(tokens) ->
        {:ok, tokens}

      {:ok, %Req.Response{status: 400}} ->
        {:error, :rejected}

      {:ok, %Req.Response{status: 429} = response} ->
        {:error, {:rate_limited, retry_after(response)}}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp retry_after(response) do
    case Req.Response.get_header(response, "retry-after") do
      [seconds | _rest] ->
        case Integer.parse(seconds) do
          {parsed, _rest} -> parsed
          :error -> 30
        end

      [] ->
        30
    end
  end

  @doc "Memoizes a measurement — or a permanent failure — for a candidate."
  @spec record(candidate(), {:ok, non_neg_integer()} | {:error, :rejected}) :: :ok
  def record(candidate, outcome) do
    {protocol, tokens} =
      case outcome do
        {:ok, measured} -> {"isolated", measured}
        {:error, :rejected} -> {"isolated-failed", -1}
      end

    Repo.insert_all(
      TokenMeasurement,
      [
        %{
          content_hash: candidate.hash,
          tokenizer_family: candidate.tokenizer_family,
          protocol: protocol,
          tokens: tokens,
          model: candidate.model,
          measured_at: DateTime.utc_now()
        }
      ],
      on_conflict: :nothing
    )

    :ok
  end

  @doc """
  Pins a measured value into every span that still estimates this block,
  renormalizing each so its sum is unchanged. Returns per-outcome counts.
  """
  @spec pin(candidate(), tokens :: non_neg_integer()) :: %{
          pinned: non_neg_integer(),
          skipped: non_neg_integer()
        }
  def pin(candidate, tokens) do
    pin_many([{candidate, tokens}])
  end

  @doc """
  Applies an ordered pass of measurements, replacing each affected request
  once. Pins retain their individual overshoot/no-free refusal rules and
  outcome counts; intermediate apportionments stay in memory. The original
  estimates survive as superseded provenance for the final published rows.

  Requests are read in bounded batches, and locked before reading their live
  rows, using the same lock as derivation. No backend is called here.
  """
  @spec pin_many([{candidate(), non_neg_integer()}]) :: %{
          pinned: non_neg_integer(),
          skipped: non_neg_integer()
        }
  def pin_many(pins) do
    pins =
      Enum.uniq_by(pins, fn {candidate, _tokens} ->
        {candidate.hash, candidate.tokenizer_family}
      end)

    pin_batches(pins, <<0::128>>, %{pinned: 0, skipped: 0})
  end

  defp pin_batches([], _cursor, totals), do: totals

  defp pin_batches(pins, cursor, totals) do
    case affected(pins, cursor) do
      [] ->
        totals

      requests ->
        totals =
          Enum.reduce(requests, totals, fn request, acc ->
            add_counts(acc, renormalize(request.request_id, pins))
          end)

        pin_batches(pins, Ecto.UUID.dump!(List.last(requests).request_id), totals)
    end
  end

  # The live pair index finds pending components. A keyset bound keeps a pass
  # over a widely shared tool definition from loading the whole ledger.
  defp affected(pins, cursor) do
    hashes = Enum.map(pins, fn {candidate, _tokens} -> candidate.hash end) |> Enum.uniq()

    Repo.all(
      from a in TokenAttribution,
        join: r in "gateway_requests",
        on: r.id == type(a.gateway_request_id, :binary_id),
        where: r.id > ^cursor and a.block_hash in ^hashes,
        where: is_nil(a.superseded_by) and a.method in @estimated and a.direction == "input",
        distinct: true,
        order_by: r.id,
        limit: 500,
        select: %{request_id: type(r.id, Ecto.UUID)}
    )
  end

  defp renormalize(request_id, pins) do
    {:ok, counts} =
      Repo.transaction(fn ->
        request =
          Repo.one(
            from r in "gateway_requests",
              where: r.id == ^Ecto.UUID.dump!(request_id),
              lock: "FOR NO KEY UPDATE",
              select: %{budget: r.attribution_budget, model: r.resolved_model}
          )

        renormalize_locked(request, request_id, pins)
      end)

    counts
  end

  defp renormalize_locked(nil, _request_id, _pins), do: %{pinned: 0, skipped: 0}

  defp renormalize_locked(request, request_id, pins) do
    original = span_rows(request_id)
    family = tokenizer_family(request.model)
    pins = Enum.filter(pins, fn {candidate, _} -> candidate.tokenizer_family == family end)
    {rows, counts} = plan_pins(original, request.budget, pins)
    publish_pins(original, rows)
    counts
  end

  defp plan_pins(rows, budget, pins) do
    Enum.reduce(pins, {rows, %{pinned: 0, skipped: 0}}, fn {candidate, tokens}, {rows, counts} ->
      {targets, rest} =
        Enum.split_with(
          rows,
          &(&1.method in @estimated and &1.block_hash == candidate.hash)
        )

      {free, fixed} = Enum.split_with(rest, &(&1.method in @estimated))

      cond do
        targets == [] ->
          {rows, counts}

        not is_integer(budget) or free == [] ->
          {rows, Map.update!(counts, :skipped, &(&1 + 1))}

        true ->
          remaining = budget - Enum.sum(Enum.map(fixed, & &1.tokens)) - tokens * length(targets)

          finish_pin(remaining, rows, targets, free, fixed, tokens, counts)
      end
    end)
  end

  defp finish_pin(remaining, rows, _targets, _free, _fixed, _tokens, counts) when remaining < 0,
    do: {rows, Map.update!(counts, :skipped, &(&1 + 1))}

  defp finish_pin(remaining, _rows, targets, free, fixed, tokens, counts) do
    shares = Apportion.split(remaining, Enum.map(free, & &1.char_len))
    pinned = Enum.map(targets, &%{&1 | tokens: tokens, method: "count_tokens"})
    free = Enum.zip_with(free, shares, &%{&1 | tokens: &2, method: "estimate"})
    {fixed ++ pinned ++ free, Map.update!(counts, :pinned, &(&1 + 1))}
  end

  defp publish_pins(original, rows) do
    originals = Map.new(original, &{&1.id, &1})
    now = DateTime.utc_now()

    replacements =
      for row <- rows,
          previous = originals[row.id],
          row.tokens != previous.tokens or row.method != previous.method,
          do: replacement(row, row.tokens, row.method, now)

    if replacements != [] do
      Repo.insert_all(TokenAttribution, Enum.map(replacements, &elem(&1, 1)))
      old_ids = Enum.map(replacements, fn {id, _row} -> Ecto.UUID.dump!(id) end)
      new_ids = Enum.map(replacements, fn {_id, row} -> Ecto.UUID.dump!(row.id) end)

      Repo.query!(
        """
        UPDATE token_attributions a SET superseded_by = links.new_id
        FROM unnest($1::uuid[], $2::uuid[]) AS links(old_id, new_id)
        WHERE a.id = links.old_id AND a.superseded_by IS NULL
        """,
        [old_ids, new_ids]
      )
    end
  end

  defp add_counts(a, b), do: %{pinned: a.pinned + b.pinned, skipped: a.skipped + b.skipped}

  defp replacement(row, tokens, method, now) do
    {row.id,
     %{
       id: Ecto.UUID.generate(),
       gateway_request_id: row.gateway_request_id,
       agent_id: row.agent_id,
       block_hash: row.block_hash,
       direction: "input",
       tokens: tokens,
       method: method,
       basis: row.basis,
       inserted_at: now
     }}
  end

  defp span_rows(request_id) do
    Repo.all(
      from a in TokenAttribution,
        join: c in ContentBlock,
        on: c.hash == a.block_hash,
        where: a.gateway_request_id == ^request_id,
        where: is_nil(a.superseded_by) and a.direction == "input",
        order_by: a.block_hash,
        select: %{
          id: a.id,
          gateway_request_id: a.gateway_request_id,
          agent_id: a.agent_id,
          block_hash: a.block_hash,
          tokens: a.tokens,
          method: a.method,
          basis: a.basis,
          char_len: c.char_len
        }
    )
  end
end
