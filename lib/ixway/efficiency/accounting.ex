defmodule Ixway.Efficiency.Accounting do
  @moduledoc """
  Full-send local exposure and conservative allocation of recorded input cost.

  Novelty/delta attribution is deliberately not used. Cost estimates require a
  complete, consistently tokenized text input, supported unchanged transport,
  caller content authority and the request's own retained capture. Canonical
  result shape is checked inside PostgreSQL; no content leaves the database.
  Cache tiers are blended, not assigned to individual positions. These are
  estimates of associated input cost, never avoidability or savings.

  Denominators admit whole requests only: 500 requests, 200,000 input positions,
  8 MiB unique canonical result content, 1 MiB per result. Statements retain a
  five-second timeout. Examples reuse the resulting per-request facts.
  """
  import Ecto.Query

  alias Ixway.Efficiency.Scope
  alias Ixway.Repo

  @request_limit 500
  @position_limit 200_000
  @tiers ~w(input cache_read cache_write cache_write_5m cache_write_1h)
  @provenances ~w(catalog override negotiated amortized tariff mixed)
  @token_method "content-block-local-tokenizer.v1"
  @cost_method "full-input-local-weighted-blended-cost.v1"
  @assumption "Local stored-text weights allocate recorded input-tier dollars proportionally; cache location is unknown. This is associated input cost, not avoidable cost or savings."

  @line_validity """
  (SELECT CASE WHEN jsonb_array_length(CASE WHEN jsonb_typeof(items)='array' THEN items ELSE '[]'::jsonb END) BETWEEN 1 AND 64 THEN NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(items) item WHERE NOT coalesce(
      jsonb_typeof(item)='object' AND item->>'usage_type' IN ('input','output','cache_read','cache_write','cache_write_5m','cache_write_1h')
      AND jsonb_typeof(item->'tokens')='number' AND item->>'tokens' ~ '^[0-9]{1,19}$'
      AND length(item->>'usd')<=64 AND item->>'usd' ~ '^[0-9]+([.][0-9]+){0,1}$'
      AND coalesce(item->>'provenance',provenance) IN ('catalog','override','negotiated','amortized','tariff','mixed'),false)
    ) ELSE false END FROM (SELECT ? AS items, ?::text AS provenance) recorded)
  """

  @metadata_columns """
  c.hash,c.block_type,c.token_len,CASE WHEN octet_length(c.tokenizer)<=194 THEN c.tokenizer END AS tokenizer,
  c.content_omitted,c.content_forgotten_at,octet_length(c.content) AS content_bytes
  """

  # The input CTE's size cannot be estimated (block sequences join chunk ranges),
  # so the planner assumes one row. The final join therefore probes content
  # blocks by primary key and reads shape reasons from one per-hash map: a join
  # against either CTE would be a nested loop over every input and every hash.
  @sql """
  WITH inputs AS MATERIALIZED (
    SELECT b.gateway_request_id AS request_id,b.position,b.block_hash
    FROM request_input_blocks b JOIN authorized a ON a.id=b.gateway_request_id
    WHERE b.gateway_request_id=ANY($1::uuid[])
      AND EXISTS (SELECT 1 FROM raw_captures c WHERE c.gateway_request_id=b.gateway_request_id)
    LIMIT 200001
  ), metadata AS MATERIALIZED (
    SELECT #{@metadata_columns}
    FROM content_blocks c JOIN (SELECT DISTINCT block_hash FROM inputs) i ON i.block_hash=c.hash
  ), budget AS (
    SELECT coalesce(sum(content_bytes) FILTER (WHERE block_type='tool_result'),0)<=8388608 AS fits
    FROM metadata
  ), decoded AS MATERIALIZED (
    SELECT m.hash,CASE
      WHEN NOT budget.fits THEN 'content_shape_budget'
      WHEN m.content_omitted OR m.content_forgotten_at IS NOT NULL OR m.content_bytes IS NULL THEN 'content_unavailable'
      WHEN m.content_bytes>1048576 THEN 'content_shape_budget'
      ELSE NULL END AS reason,
      CASE WHEN budget.fits AND NOT m.content_omitted AND m.content_forgotten_at IS NULL
                     AND m.content_bytes<=1048576
        THEN CASE WHEN pg_input_is_valid(convert_from(c.content,'UTF8'),'jsonb')
          THEN convert_from(c.content,'UTF8')::jsonb END END AS body
    FROM metadata m JOIN content_blocks c ON c.hash=m.hash CROSS JOIN budget
    WHERE m.block_type='tool_result'
  ), shapes AS MATERIALIZED (
    SELECT hash,coalesce(reason,CASE
      WHEN body IS NULL THEN 'malformed_content'
      WHEN body->>'type' IS DISTINCT FROM 'tool_result' OR (body-'type'-'content'-'tool_use_id'-'is_error')<>'{}'::jsonb
        THEN 'non_text_content'
      WHEN jsonb_typeof(body->'content')='string' THEN NULL
      WHEN jsonb_typeof(body->'content')='array' AND jsonb_array_length(CASE WHEN jsonb_typeof(body->'content')='array' THEN body->'content' ELSE '[]'::jsonb END)<=32
        AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(body->'content')='array' THEN body->'content' ELSE '[]'::jsonb END) part
          WHERE NOT coalesce((jsonb_typeof(part)='string' OR
            (part->>'type' IN ('text','output_text') AND jsonb_typeof(part->'text')='string'
             AND (part-'type'-'text')='{}'::jsonb)),false)) THEN NULL
      ELSE 'non_text_content' END) AS reason
    FROM decoded
  ), shape_reasons AS (
    SELECT coalesce(jsonb_object_agg(encode(hash,'hex'),reason),'{}'::jsonb) AS reasons FROM shapes
  ), selected AS (
    SELECT * FROM unnest($2::uuid[],$3::integer[],$4::bytea[]) AS p(request_id,position,block_hash)
  )
  SELECT i.request_id,count(*)::bigint,count(m.hash)::bigint,
    count(*) FILTER (WHERE m.block_type='tool_def')::bigint,
    count(*) FILTER (WHERE m.block_type NOT IN ('text','tool_use','tool_result','thinking','redacted_thinking','tool_def'))::bigint,
    count(*) FILTER (WHERE m.block_type IN ('thinking','redacted_thinking'))::bigint,
    count(*) FILTER (WHERE m.block_type NOT IN ('thinking','redacted_thinking') AND
      (m.token_len IS NULL OR m.token_len<0 OR m.tokenizer IS NULL OR m.tokenizer=''))::bigint,
    count(DISTINCT m.tokenizer) FILTER (WHERE m.block_type NOT IN ('thinking','redacted_thinking'))::bigint,
    min(m.tokenizer) FILTER (WHERE m.block_type NOT IN ('thinking','redacted_thinking')),
    coalesce(sum(m.token_len) FILTER (WHERE m.block_type NOT IN ('thinking','redacted_thinking')),0),
    CASE WHEN count(*) FILTER (WHERE m.block_type NOT IN ('thinking','redacted_thinking')
      AND (m.content_omitted OR m.content_forgotten_at IS NOT NULL OR m.content_bytes IS NULL))>0
      THEN 'content_unavailable' ELSE min((SELECT reasons FROM shape_reasons)->>encode(i.block_hash,'hex')) END,
    coalesce(jsonb_object_agg(i.position::text,jsonb_build_array(encode(i.block_hash,'hex'),m.token_len))
      FILTER (WHERE p.request_id IS NOT NULL),'{}'::jsonb)
  FROM inputs i LEFT JOIN LATERAL (SELECT #{@metadata_columns} FROM content_blocks c WHERE c.hash=i.block_hash) m ON true
    LEFT JOIN selected p ON p.request_id=i.request_id AND p.position=i.position AND p.block_hash=i.block_hash
  GROUP BY i.request_id
  """

  @doc "Load bounded accounting facts for already retained occurrences under fresh current scope."
  @spec requests(
          scope :: Ixway.Query.Scope.t(),
          project_id :: Ecto.UUID.t(),
          positions :: [map()]
        ) :: [map()]
  def requests(scope, project_id, positions) do
    ids = positions |> Enum.map(& &1.request_id) |> Enum.uniq()
    base = Scope.requests(scope, project_id)

    rows =
      from(r in subquery(base),
        left_join: s in "block_sequences",
        on: s.gateway_request_id == r.id,
        where: r.id in ^ids,
        order_by: [desc: r.requested_at, asc: r.id],
        select: %{
          id: r.id,
          virtual_key_id: r.virtual_key_id,
          total_input_tokens: r.total_input_tokens,
          cost_usd: r.cost_usd,
          cost_basis: r.cost_basis,
          cost_provenance: r.cost_provenance,
          unpriced: r.unpriced,
          ingress_dialect: r.ingress_dialect,
          egress_path: r.egress_path,
          shape_outcome: r.shape_outcome,
          cache_miss_class: r.cache_miss_class,
          sequence_len: s.len,
          valid_cost_lines: fragment(@line_validity, r.cost_line_items, r.cost_provenance),
          has_cost_lines:
            fragment(
              "CASE WHEN jsonb_typeof(?)='array' THEN jsonb_array_length(?)>0 ELSE false END",
              r.cost_line_items,
              r.cost_line_items
            ),
          captured:
            fragment("EXISTS (SELECT 1 FROM raw_captures c WHERE c.gateway_request_id=?)", r.id)
        }
      )
      |> all()

    {admitted, reasons} = preflight(rows, Scope.content?(scope))
    facts = denominator(base, admitted, positions)
    prices = prices(base, admitted)

    Enum.map(rows, fn row ->
      fact = Map.get(facts, row.id, %{reason: Map.get(reasons, row.id, "incomplete_input")})
      fact = qualify(row, fact, Map.get(prices, row.id))
      Map.put(row, :input_accounting, fact)
    end)
  end

  defp preflight(rows, content?) do
    {admitted, reasons, _count, _positions} =
      Enum.reduce(rows, {[], %{}, 0, 0}, fn row, {selected, reasons, n, positions} ->
        reason = admission_reason(row, content?, n, positions)

        if reason,
          do: {selected, Map.put(reasons, row.id, reason), n, positions},
          else: {[row | selected], reasons, n + 1, positions + row.sequence_len}
      end)

    {admitted, reasons}
  end

  defp admission_reason(row, content?, n, positions) do
    cond do
      not row.has_cost_lines or not valid_count?(row.total_input_tokens) ->
        "input_price_incomplete"

      not content? ->
        "content_restricted"

      not row.captured ->
        "capture_unavailable"

      true ->
        transport_reason(row) || budget_reason(row, n, positions)
    end
  end

  defp transport_reason(row) do
    cond do
      row.egress_path != "passthrough" or row.shape_outcome == "shaped" ->
        "unsupported_transport"

      # The stored ingress dialect names (`Gateway.ModelCatalog.ingress_dialects/0`);
      # Responses traffic is stored as "responses".
      row.ingress_dialect not in ~w(anthropic openai_chat responses) ->
        "unsupported_dialect"

      true ->
        nil
    end
  end

  defp budget_reason(row, n, positions) do
    cond do
      not is_integer(row.sequence_len) or row.sequence_len <= 0 ->
        "incomplete_input"

      n >= @request_limit or positions + row.sequence_len > @position_limit ->
        "denominator_budget"

      true ->
        nil
    end
  end

  defp denominator(_base, [], _positions), do: %{}

  # SQL combines the constant statement with Ecto-compiled Scope.requests/2.
  # Only generated placeholder indices are shifted; caller values stay in the
  # separately bound params/authorized_params arrays, never in SQL text.
  # sobelow_skip ["SQL.Query"]
  defp denominator(base, rows, positions) do
    ids = Enum.map(rows, & &1.id)
    wanted = MapSet.new(ids)

    selected =
      positions
      |> Enum.filter(&MapSet.member?(wanted, &1.request_id))
      |> Enum.uniq_by(&footprint/1)

    params = [
      Enum.map(ids, &Ecto.UUID.dump!/1),
      Enum.map(selected, &Ecto.UUID.dump!(&1.request_id)),
      Enum.map(selected, & &1.position),
      Enum.map(selected, & &1.block_hash)
    ]

    authorized = from r in subquery(base), where: r.id in ^ids, select: %{id: r.id}
    {authorized_sql, authorized_params} = Repo.to_sql(:all, authorized)

    shifted =
      Regex.replace(~r/\$(\d+)/, authorized_sql, fn _, index ->
        "$#{String.to_integer(index) + 4}"
      end)

    sql =
      String.replace_prefix(
        @sql,
        "WITH inputs AS",
        "WITH authorized AS MATERIALIZED (" <> shifted <> "), inputs AS"
      )

    case Repo.query(sql, params ++ authorized_params,
           timeout: 5_000,
           prepare: :unnamed,
           mode: query_mode()
         ) do
      {:ok, %{rows: facts}} -> denominator_facts(facts, ids)
      {:error, _} -> Map.new(rows, &{&1.id, %{reason: "classification_unavailable"}})
    end
  end

  # SAVEPOINT only inside a transaction; Postgres refuses it outside one, so a
  # plain read would always fall back to "classification_unavailable".
  defp query_mode, do: if(Repo.in_transaction?(), do: :savepoint, else: :transaction)

  @doc false
  @spec denominator_facts(facts :: [[term()]], admitted_ids :: [binary()]) :: map()
  def denominator_facts(facts, admitted_ids) do
    # An excess row proves the preflight lengths were stale. A global limit can
    # coincidentally truncate another request to its declared length, so none of
    # this truncated snapshot can establish a complete denominator.
    count = Enum.reduce(facts, 0, fn [_id, count | _], sum -> sum + count end)

    if count > @position_limit,
      do: Map.new(admitted_ids, &{&1, %{reason: "denominator_budget"}}),
      else: Map.new(facts, &decode/1)
  end

  defp decode([
         id,
         count,
         metadata,
         definitions,
         unsupported,
         thinking,
         missing,
         vocabularies,
         tokenizer,
         weight,
         shape,
         selected
       ]) do
    {Ecto.UUID.load!(id),
     %{
       count: count,
       metadata: metadata,
       definitions: definitions,
       unsupported: unsupported,
       thinking: thinking,
       missing: missing,
       vocabularies: vocabularies,
       tokenizer: tokenizer,
       weight: weight,
       shape: shape,
       selected: selected
     }}
  end

  defp prices(_base, []), do: %{}

  defp prices(base, rows) do
    ids = Enum.map(rows, & &1.id)

    from(r in subquery(base),
      where: r.id in ^ids,
      select:
        {r.id,
         fragment(
           "CASE WHEN octet_length(?::text)<=16384 AND jsonb_typeof(?)='array' THEN CASE WHEN jsonb_array_length(?)<=64 THEN ? END END",
           r.cost_line_items,
           r.cost_line_items,
           r.cost_line_items,
           r.cost_line_items
         ),
         fragment(
           "CASE WHEN octet_length(?::text)<=16384 THEN jsonb_build_object('input_tokens',?->'input_tokens','input_includes_cached',?->'input_includes_cached','cache_read_tokens',?->'cache_read_tokens','cache_write_tokens',?->'cache_write_tokens','cache_write_5m_tokens',?->'cache_write_5m_tokens','cache_write_1h_tokens',?->'cache_write_1h_tokens') END",
           r.usage,
           r.usage,
           r.usage,
           r.usage,
           r.usage,
           r.usage,
           r.usage
         )}
    )
    |> all()
    |> Map.new(fn {id, lines, usage} -> {id, {lines, usage}} end)
  end

  defp qualify(_row, %{reason: _} = fact, _price), do: fact

  defp qualify(row, fact, price) do
    case denominator_reason(row, fact) do
      nil ->
        case input_cost(row, price) do
          {:ok, usd, provenance} -> Map.merge(fact, %{usd: usd, provenance: provenance})
          {:error, reason} -> %{reason: reason}
        end

      reason ->
        %{reason: reason}
    end
  end

  defp denominator_reason(row, fact) do
    cond do
      fact.count != row.sequence_len or fact.metadata != fact.count -> "incomplete_input"
      fact.definitions > 0 -> "tool_loading_unknown"
      fact.unsupported > 0 -> "unsupported_block_type"
      fact.thinking > 0 and row.ingress_dialect != "anthropic" -> "unsupported_thinking"
      fact.shape != nil -> fact.shape
      true -> token_reason(fact)
    end
  end

  defp token_reason(fact) do
    cond do
      fact.missing > 0 -> "missing_local_tokens"
      fact.vocabularies != 1 -> "mixed_tokenizers"
      not valid_tokenizer?(fact.tokenizer) -> "tokenizer_provenance_unknown"
      fact.weight <= 0 -> "empty_denominator"
      true -> nil
    end
  end

  defp input_cost(row, {lines, usage}) when is_list(lines) and is_map(usage) do
    inputs = Enum.filter(lines, &(is_map(&1) and &1["usage_type"] in @tiers))

    with true <- Enum.all?(lines, &is_map/1),
         true <- valid_count?(row.total_input_tokens) and row.total_input_tokens > 0,
         true <- inputs != [],
         {:ok, usd, tokens} <- sum_lines(inputs, row.cost_provenance),
         true <- tokens == row.total_input_tokens,
         true <- usage_matches?(inputs, usage, row.total_input_tokens),
         true <- within_total?(usd, row.cost_usd) do
      {:ok, usd, input_provenance(inputs, row.cost_provenance)}
    else
      _ -> {:error, "input_price_incomplete"}
    end
  end

  defp input_cost(_row, _price), do: {:error, "input_price_incomplete"}

  defp input_provenance(lines, fallback) do
    case Enum.map(lines, &provenance(&1["provenance"] || fallback)) |> Enum.uniq() do
      [source] -> source
      _ -> "mixed"
    end
  end

  defp sum_lines(lines, request_provenance) do
    Enum.reduce_while(lines, {:ok, Decimal.new(0), 0}, fn line, {:ok, usd, tokens} ->
      with true <- valid_count?(line["tokens"]),
           %Decimal{} = amount <- decimal(line["usd"]),
           source when source in @provenances <- line["provenance"] || request_provenance do
        {:cont, {:ok, Decimal.add(usd, amount), tokens + line["tokens"]}}
      else
        _ -> {:halt, :invalid}
      end
    end)
  end

  defp usage_matches?(lines, usage, total) do
    grouped =
      Enum.reduce(
        lines,
        %{},
        &Map.update(&2, &1["usage_type"], &1["tokens"], fn n -> n + &1["tokens"] end)
      )

    cache = Enum.reduce(Enum.drop(@tiers, 1), 0, &(Map.get(grouped, &1, 0) + &2))
    input = usage["input_tokens"]
    includes = usage["input_includes_cached"]

    input_matches =
      valid_count?(input) and is_boolean(includes) and
        input == if(includes, do: total, else: Map.get(grouped, "input", 0))

    cache_matches = Enum.all?(Enum.drop(@tiers, 1), &cache_matches?(&1, grouped, usage))
    split_writes = Map.get(grouped, "cache_write_5m", 0) + Map.get(grouped, "cache_write_1h", 0)
    overlapping_writes = split_writes > 0 and Map.get(grouped, "cache_write", 0) > 0
    input_matches and cache_matches and cache <= total and not overlapping_writes
  end

  defp cache_matches?("cache_write", grouped, usage) do
    aggregate = usage["cache_write_tokens"]
    split = Map.get(grouped, "cache_write_5m", 0) + Map.get(grouped, "cache_write_1h", 0)

    if split > 0 and Map.get(grouped, "cache_write", 0) == 0,
      do: aggregate in [nil, 0, split],
      else: cache_matches_count?(aggregate, Map.get(grouped, "cache_write", 0))
  end

  defp cache_matches?(tier, grouped, usage),
    do: cache_matches_count?(usage[tier <> "_tokens"], Map.get(grouped, tier, 0))

  defp cache_matches_count?(actual, expected),
    do: (is_nil(actual) and expected == 0) or actual == expected

  defp within_total?(_usd, nil), do: true

  defp within_total?(usd, total) do
    case decimal(total) do
      nil -> false
      known -> Decimal.compare(usd, known) != :gt
    end
  end

  @doc "Aggregate exact occurrence union and unique whole requests; no database reads."
  @spec metrics(positions :: [map()], requests :: [map()]) :: map()
  def metrics(positions, requests) do
    positions = Enum.uniq_by(positions, &footprint/1)
    requests = Enum.uniq_by(requests, & &1.id)

    token_metrics(positions)
    |> Map.merge(cost_metrics(positions, requests))
    |> Map.merge(provider_metrics(requests))
  end

  defp token_metrics(positions) do
    known = Enum.filter(positions, &local_counted?/1)

    tokenizers = known |> Enum.map(& &1.tokenizer) |> Enum.uniq()
    common = length(tokenizers) == 1
    subtotal = if common, do: Enum.sum(Enum.map(known, & &1.local_tokens))
    complete = positions != [] and common and length(known) == length(positions)

    %{
      "local_token_occurrences" => if(complete, do: subtotal),
      "known_local_token_occurrences" => subtotal,
      "token_counted_positions" => length(known),
      "token_total_positions" => length(positions),
      "token_coverage" => token_coverage(tokenizers, known, complete),
      "token_method" => @token_method,
      "tokenizer" => if(common, do: hd(tokenizers))
    }
  end

  defp local_counted?(position),
    do:
      valid_count?(position.local_tokens) and is_binary(position.tokenizer) and
        position.tokenizer != ""

  defp token_coverage([_, _ | _], _known, _complete), do: "mixed_tokenizers"
  defp token_coverage(_tokenizers, [], _complete), do: "unknown"
  defp token_coverage(_tokenizers, _known, true), do: "complete"
  defp token_coverage(_tokenizers, _known, false), do: "partial"

  defp cost_metrics(positions, requests) do
    grouped = Enum.group_by(positions, & &1.request_id)
    estimates = Enum.map(requests, &estimate(&1, Map.get(grouped, &1.id, [])))
    known = for {:ok, usd} <- estimates, do: usd
    reasons = for {:error, reason} <- estimates, do: reason
    totals = Enum.map(requests, &associated/1) |> Enum.reject(&is_nil/1)

    %{
      "estimated_attributable_input_cost_usd" => complete_sum(known, length(requests)),
      "known_estimated_attributable_input_cost_usd" => sum(known),
      "attributable_priced_requests" => length(known),
      "attributable_total_requests" => length(requests),
      "attributable_cost_method" => @cost_method,
      "attributable_cost_assumption" => @assumption,
      "attributable_cost_coverage" => coverage(length(known), length(requests)),
      "attributable_cost_reasons" => Enum.frequencies(reasons),
      "attributable_cost_provenance" =>
        requests
        |> Enum.filter(&match?({:ok, _}, estimate(&1, Map.get(grouped, &1.id, []))))
        |> Enum.frequencies_by(& &1.input_accounting.provenance),
      "associated_cost_usd" => complete_sum(totals, length(requests)),
      "known_associated_cost_usd" => sum(totals),
      "priced_requests" => length(totals),
      "associated_priced_requests" => length(totals),
      "associated_total_requests" => length(requests),
      "associated_cost_coverage" => coverage(length(totals), length(requests)),
      "associated_cost_provenance" => provenance_counts(requests, &(not is_nil(associated(&1))))
    }
  end

  defp estimate(%{input_accounting: %{reason: reason}}, _positions), do: {:error, reason}

  defp estimate(%{input_accounting: fact}, positions) do
    weights = Enum.map(positions, &selected_weight(fact.selected, &1))

    if weights != [] and Enum.all?(weights, &is_integer/1) and Enum.sum(weights) <= fact.weight do
      {:ok,
       Decimal.mult(
         fact.usd,
         Decimal.div(Decimal.new(Enum.sum(weights)), Decimal.new(fact.weight))
       )}
    else
      {:error, "selected_evidence_changed"}
    end
  end

  defp estimate(_request, _positions), do: {:error, "denominator_unavailable"}

  defp selected_weight(selected, position) do
    case selected[Integer.to_string(position.position)] do
      [hash, weight] when is_integer(weight) and weight >= 0 ->
        if hash == Base.encode16(position.block_hash, case: :lower), do: weight

      _ ->
        nil
    end
  end

  defp associated(request) do
    lines? = Map.get(request, :valid_cost_lines, false)

    supported =
      Map.get(request, :cost_provenance) == "amortized" and
        Map.get(request, :cost_basis) == "amortized_observed" and
        Map.get(request, :unpriced) == false

    if Map.get(request, :cost_basis) != "subscription_unallocated" and (lines? or supported),
      do: decimal(request.cost_usd)
  end

  defp provider_metrics(requests) do
    known = Enum.filter(requests, &valid_count?(&1.total_input_tokens))
    subtotal = if known != [], do: Enum.sum(Enum.map(known, & &1.total_input_tokens))

    %{
      "provider_input_tokens" =>
        if(requests != [] and length(known) == length(requests), do: subtotal),
      "provider_input_known_tokens" => subtotal,
      "provider_usage_requests" => length(known)
    }
  end

  defp provenance_counts(requests, predicate),
    do:
      requests
      |> Enum.filter(predicate)
      |> Enum.frequencies_by(&provenance(Map.get(&1, :cost_provenance)))

  defp provenance(value) when value in @provenances, do: value
  defp provenance(_), do: "unknown"
  defp coverage(0, _), do: "unknown"
  defp coverage(n, n), do: "complete"
  defp coverage(_, _), do: "partial"
  defp sum([]), do: nil

  defp sum(values),
    do: values |> Enum.reduce(Decimal.new(0), &Decimal.add/2) |> Decimal.to_string(:normal)

  defp complete_sum(values, n), do: if(n > 0 and length(values) == n, do: sum(values))
  defp valid_count?(n), do: is_integer(n) and n >= 0 and n <= 9_223_372_036_854_775_807

  defp valid_tokenizer?(value) when is_binary(value) and byte_size(value) <= 194,
    do:
      Regex.match?(
        ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}(?:\/[A-Za-z0-9][A-Za-z0-9._-]{0,63})?@[0-9a-fA-F]{12,64}\z/,
        value
      )

  defp valid_tokenizer?(_), do: false

  defp decimal(%Decimal{coef: c, exp: e, sign: 1} = n)
       when is_integer(c) and c >= 0 and e >= -18 and e <= 18, do: n

  defp decimal(n) when is_integer(n) and n >= 0, do: Decimal.new(n)

  defp decimal(n) when is_binary(n) and byte_size(n) <= 64 do
    if Regex.match?(~r/\A\d+(?:\.\d+)?\z/, n), do: Decimal.new(n)
  end

  defp decimal(_), do: nil
  defp footprint(p), do: {p.request_id, p.position, p.block_hash}
  defp all(query), do: Repo.all(query, timeout: 5_000, prepare: :unnamed)
end
