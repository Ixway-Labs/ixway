defmodule Ixway.Efficiency.AccountingTest do
  use Ixway.DataCase, async: false

  alias Ixway.{Access, AccountsFixtures, EfficiencyFixtures}
  alias Ixway.Efficiency.{Accounting, Scope}
  alias Ixway.Observe.{Blocks, ContentBlock, RequestRecord}
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Operator.{Settings, SettingsCache}

  @tokenizer "owner/tokenizer@012345abcdef"

  setup do
    settings = [
      {"query.enabled", true},
      {"query.prose_visible", true},
      {"insights.individual_level", true},
      {"insights.min_group_size", 1},
      {"insights.individual_narratives", true}
    ]

    cached = Map.new(settings, fn {k, _} -> {k, :ets.lookup(SettingsCache.table(), k)} end)

    on_exit(fn ->
      for {key, rows} <- cached do
        :ets.delete(SettingsCache.table(), key)
        Enum.each(rows, &:ets.insert(SettingsCache.table(), &1))
      end
    end)

    for {k, v} <- settings, do: Settings.put(k, v, nil, "accounting-test")
    user = AccountsFixtures.user_fixture(%{role: "owner", people_read: true, content_read: true})
    caller = Access.scope(user)
    f = EfficiencyFixtures.seed(caller: caller)
    count_inputs(f.ids)
    for id <- f.ids, do: price(id)
    %{f: f, caller: caller, scope: Scope.for_caller(caller)}
  end

  test "unrelated stored text and results do not enter fixture selection or updates", ctx do
    text =
      unrelated_block(%{"type" => "text", "text" => "Unrelated text #{Ecto.UUID.generate()}"})

    result =
      unrelated_block(%{
        "type" => "tool_result",
        "tool_use_id" => Ecto.UUID.generate(),
        "content" => "Unrelated result"
      })

    count_inputs(ctx.f.ids)
    assert Repo.get!(ContentBlock, text.hash).token_len == 777
    assert Repo.get!(ContentBlock, result.hash).token_len == 777
    assert shared_preamble(ctx.f).hash != text.hash
    assert shared_result(ctx.f).hash != result.hash
    m = metrics(ctx)
    assert m["local_token_occurrences"] == 400
    assert m["attributable_priced_requests"] == 4
  end

  test "full reconstructed input weights allocate only recorded input dollars on every send",
       ctx do
    {positions, requests} = read(ctx)
    metrics = Accounting.metrics(positions ++ positions, requests ++ requests)
    assert metrics["local_token_occurrences"] == 400
    assert metrics["token_coverage"] == "complete"
    assert metrics["provider_usage_requests"] == 4
    assert metrics["attributable_priced_requests"] == 4
    assert metrics["attributable_cost_coverage"] == "complete"
    assert metrics["attributable_cost_provenance"] == %{"catalog" => 4}
    assert Decimal.equal?(Decimal.new(metrics["associated_cost_usd"]), Decimal.new("1.2"))

    expected =
      Enum.reduce(requests, Decimal.new(0), fn r, acc ->
        Decimal.add(acc, Decimal.div(Decimal.new("10"), Decimal.new(r.total_input_tokens)))
      end)

    assert Decimal.equal?(Decimal.new(metrics["estimated_attributable_input_cost_usd"]), expected)
    assert metrics["attributable_cost_assumption"] =~ "cache location is unknown"
    refute inspect(metrics) =~ "Required reference material"
    # Later inputs physically store suffixes; denominator still includes inherited result.
    assert Repo.one(
             from b in "request_blocks",
               where:
                 b.gateway_request_id == type(^List.last(ctx.f.ids), :binary_id) and
                   b.direction == "input",
               select: count()
           ) < List.last(requests).sequence_len
  end

  test "cache discounts and marginal lines are included without treating whole-request cost as input",
       ctx do
    for id <- ctx.f.ids do
      row = Repo.get!(RequestRecord, id)
      tokens = row.total_input_tokens

      lines = [
        line("input", tokens - 200, "0.04"),
        line("cache_read", 100, "0.01"),
        line("cache_read", 100, "0.02"),
        line("output", 50, "0.20")
      ]

      Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
        set: [
          usage: %{
            "input_tokens" => tokens - 200,
            "input_includes_cached" => false,
            "cache_read_tokens" => 200
          },
          cost_line_items: lines,
          cost_usd: Decimal.new("0.27")
        ]
      )
    end

    {positions, requests} = read(ctx)
    m = Accounting.metrics(positions, requests)

    expected =
      Enum.reduce(requests, Decimal.new(0), fn r, sum ->
        Decimal.add(sum, Decimal.div(Decimal.new("7"), Decimal.new(r.total_input_tokens)))
      end)

    assert Decimal.equal?(Decimal.new(m["estimated_attributable_input_cost_usd"]), expected)
    assert Decimal.equal?(Decimal.new(m["associated_cost_usd"]), Decimal.new("1.08"))
  end

  test "missing usage or pricing keeps total unknown but preserves explicitly covered subtotal",
       ctx do
    id = hd(ctx.f.ids)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
      set: [total_input_tokens: nil, cost_usd: nil]
    )

    m = metrics(ctx)
    assert m["estimated_attributable_input_cost_usd"] == nil
    assert m["known_estimated_attributable_input_cost_usd"] != nil
    assert m["attributable_priced_requests"] == 3
    assert m["associated_cost_usd"] == nil
    assert Decimal.equal?(Decimal.new(m["known_associated_cost_usd"]), Decimal.new("0.9"))
    assert m["provider_input_tokens"] == nil
    assert m["provider_input_known_tokens"] > 0
    assert m["provider_usage_requests"] == 3
  end

  test "partial local counts and mixed vocabularies never become fabricated complete exposure",
       ctx do
    {positions, requests} = read(ctx)
    [first | rest] = positions
    partial = Accounting.metrics([%{first | local_tokens: nil} | rest], requests)
    assert partial["local_token_occurrences"] == nil
    assert partial["known_local_token_occurrences"] == 300
    assert partial["token_counted_positions"] == 3
    assert partial["token_coverage"] == "partial"

    mixed =
      Accounting.metrics([%{first | tokenizer: "another/model@abcdef012345"} | rest], requests)

    assert mixed["known_local_token_occurrences"] == nil
    assert mixed["token_coverage"] == "mixed_tokenizers"
  end

  test "cost numerator comes from current denominator even after late token enrichment", ctx do
    old = positions(ctx.f.ids)

    Repo.update_all(from(c in input_content(ctx.f.ids), where: c.block_type == "tool_result"),
      set: [token_len: 200]
    )

    requests = Accounting.requests(ctx.scope, ctx.f.project.id, old)
    m = Accounting.metrics(old, requests)

    expected =
      Enum.reduce(requests, Decimal.new(0), fn r, acc ->
        Decimal.add(
          acc,
          Decimal.mult(
            Decimal.new("0.1"),
            Decimal.div(Decimal.new(200), Decimal.new(r.sequence_len * 100 + 100))
          )
        )
      end)

    assert Decimal.equal?(Decimal.new(m["estimated_attributable_input_cost_usd"]), expected)
    [p | rest] = old

    forged =
      Accounting.metrics([%{p | block_hash: :crypto.hash(:sha256, "changed")} | rest], requests)

    assert forged["attributable_cost_reasons"]["selected_evidence_changed"] == 1
  end

  test "content restriction and each request's capture independently gate shape inspection",
       ctx do
    Settings.put("query.prose_visible", false, nil, "accounting-test")
    restricted = metrics(ctx)
    assert restricted["local_token_occurrences"] == 400
    assert restricted["attributable_cost_reasons"] == %{"content_restricted" => 4}
    Settings.put("query.prose_visible", true, nil, "accounting-test")
    id = hd(ctx.f.ids)

    Repo.delete_all(
      from(c in "raw_captures", where: c.gateway_request_id == type(^id, :binary_id))
    )

    withdrawn = metrics(ctx)
    assert withdrawn["attributable_cost_reasons"] == %{"capture_unavailable" => 1}
    assert withdrawn["attributable_priced_requests"] == 3
  end

  test "nested multimodal and malformed or unavailable canonical content abstain", ctx do
    block = shared_result(ctx.f)

    variants = [
      {Jason.encode!(%{
         "type" => "tool_result",
         "content" => [%{"type" => "image", "source" => %{"data" => "private"}}]
       }), "non_text_content"},
      {Jason.encode!(%{"type" => "tool_result", "content" => [%{"type" => "text"}]}),
       "non_text_content"},
      {"{invalid", "malformed_content"},
      {nil, "content_unavailable"},
      {String.duplicate("x", 1_048_577), "content_shape_budget"}
    ]

    for {content, reason} <- variants do
      Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash),
        set: [content: content]
      )

      m = metrics(ctx)
      assert m["attributable_cost_reasons"] == %{reason => 4}
      assert m["local_token_occurrences"] == 400
    end

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash),
      set: [content: <<255>>]
    )

    assert metrics(ctx)["attributable_cost_reasons"] == %{"classification_unavailable" => 4}
  end

  test "deferred definitions, unknown types and transformed transport are never silently allocated",
       ctx do
    block = shared_preamble(ctx.f)

    for {type, reason} <- [
          {"tool_def", "tool_loading_unknown"},
          {"image", "unsupported_block_type"}
        ] do
      Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash),
        set: [block_type: type]
      )

      assert metrics(ctx)["attributable_cost_reasons"] == %{reason => 4}
    end

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash),
      set: [block_type: "text"]
    )

    Repo.update_all(from(r in RequestRecord, where: r.id in ^ctx.f.ids), set: [egress_path: nil])
    assert metrics(ctx)["attributable_cost_reasons"] == %{"unsupported_transport" => 4}
  end

  test "stored Responses traffic is a supported dialect; an unknown one abstains", ctx do
    baseline = metrics(ctx)["attributable_cost_reasons"]
    refute Map.has_key?(baseline, "unsupported_dialect")

    Repo.update_all(from(r in RequestRecord, where: r.id in ^ctx.f.ids),
      set: [ingress_dialect: "responses"]
    )

    assert metrics(ctx)["attributable_cost_reasons"] == baseline

    Repo.update_all(from(r in RequestRecord, where: r.id in ^ctx.f.ids),
      set: [ingress_dialect: "openai_responses"]
    )

    assert metrics(ctx)["attributable_cost_reasons"] == %{"unsupported_dialect" => 4}
  end

  test "missing denominator count and incomplete reconstruction are explicit", ctx do
    block = shared_preamble(ctx.f)
    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash), set: [token_len: nil])
    assert metrics(ctx)["attributable_cost_reasons"] == %{"missing_local_tokens" => 4}
    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash), set: [token_len: 100])
    id = hd(ctx.f.ids)
    Sequence.release([Ecto.UUID.dump!(id)])

    Repo.delete_all(
      from b in "request_blocks",
        where:
          b.gateway_request_id == type(^id, :binary_id) and b.position == 0 and
            b.direction == "input"
    )

    assert metrics(ctx)["attributable_cost_reasons"] == %{"incomplete_input" => 1}
  end

  test "forgotten non-result denominator content withdraws cost qualification", ctx do
    block = shared_preamble(ctx.f)

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash),
      set: [content: nil, content_forgotten_at: DateTime.utc_now()]
    )

    m = metrics(ctx)
    assert m["attributable_cost_reasons"] == %{"content_unavailable" => 4}
    assert m["local_token_occurrences"] == 400
  end

  test "whole-request denominator budget declines rather than using a suffix", ctx do
    id = hd(ctx.f.ids)

    Repo.update_all(
      from(s in "block_sequences", where: s.gateway_request_id == type(^id, :binary_id)),
      set: [len: 200_001]
    )

    m = metrics(ctx)
    assert m["attributable_cost_reasons"] == %{"denominator_budget" => 1}
    assert m["attributable_priced_requests"] == 3
    assert m["attributable_cost_coverage"] == "partial"
  end

  test "overflow invalidates every denominator, including coincidentally matching truncated requests" do
    first = Ecto.UUID.generate()
    second = Ecto.UUID.generate()
    absent = Ecto.UUID.generate()

    facts = fn count ->
      [Ecto.UUID.dump!(second), count, count, 0, 0, 0, 0, 1, @tokenizer, count * 100, nil, %{}]
    end

    first_fact = [
      Ecto.UUID.dump!(first),
      150_000,
      150_000,
      0,
      0,
      0,
      0,
      1,
      @tokenizer,
      15_000_000,
      nil,
      %{}
    ]

    overflow = Accounting.denominator_facts([first_fact, facts.(50_001)], [first, second, absent])
    assert overflow == Map.new([first, second, absent], &{&1, %{reason: "denominator_budget"}})
    exact = Accounting.denominator_facts([first_fact, facts.(50_000)], [first, second])
    assert exact[first].count == 150_000
    assert exact[second].count == 50_000
    refute Map.has_key?(exact[second], :reason)
  end

  test "501 complete inherited requests admit only 500 whole denominators", ctx do
    original = hd(ctx.f.ids)
    ids = clone_requests(original, 501)
    [position] = positions([original])
    positions = Enum.map(ids, &%{position | request_id: &1})
    requests = Accounting.requests(ctx.scope, ctx.f.project.id, positions)
    m = Accounting.metrics(positions, requests)
    assert m["attributable_total_requests"] == 501
    assert m["attributable_priced_requests"] == 500
    assert m["attributable_cost_reasons"] == %{"denominator_budget" => 1}
    assert m["estimated_attributable_input_cost_usd"] == nil
    assert m["known_estimated_attributable_input_cost_usd"] != nil
    assert m["associated_priced_requests"] == 501
  end

  test "unique canonical shape bytes have an aggregate eight MiB ceiling", ctx do
    cohorts =
      for _ <- 1..9 do
        EfficiencyFixtures.seed(
          caller: ctx.caller,
          project: ctx.f.project,
          key: ctx.f.key,
          requests: 1,
          text: String.duplicate("x", 1_000_000)
        )
      end

    ids = Enum.flat_map(cohorts, & &1.ids)
    count_inputs(ids)
    Enum.each(ids, &price/1)
    positions = positions(ids)
    requests = Accounting.requests(ctx.scope, ctx.f.project.id, positions)
    m = Accounting.metrics(positions, requests)
    assert m["attributable_cost_reasons"] == %{"content_shape_budget" => 9}
    assert m["local_token_occurrences"] == 900
    assert m["associated_priced_requests"] == 9
  end

  test "cache write TTL splits reconcile an accompanying aggregate without double counting",
       ctx do
    for id <- ctx.f.ids do
      r = Repo.get!(RequestRecord, id)

      lines = [
        line("input", r.total_input_tokens - 200, "0.04"),
        line("cache_write_5m", 100, "0.03"),
        line("cache_write_1h", 100, "0.05")
      ]

      Repo.update_all(from(q in RequestRecord, where: q.id == ^id),
        set: [
          cost_line_items: lines,
          usage: %{
            "input_tokens" => r.total_input_tokens - 200,
            "input_includes_cached" => false,
            "cache_write_tokens" => 200,
            "cache_write_5m_tokens" => 100,
            "cache_write_1h_tokens" => 100
          }
        ]
      )
    end

    assert metrics(ctx)["attributable_priced_requests"] == 4

    Repo.update_all(from(r in RequestRecord, where: r.id in ^ctx.f.ids),
      set: [cost_usd: Decimal.new("-1")]
    )

    assert metrics(ctx)["attributable_cost_reasons"] == %{"input_price_incomplete" => 4}
  end

  test "only explicitly supported line-less recorded costs can contribute whole-request amounts",
       ctx do
    {positions, requests} = read(ctx)
    [r | _] = requests
    own = Enum.filter(positions, &(&1.request_id == r.id))

    for attrs <- [
          %{
            cost_usd: Decimal.new(0),
            has_cost_lines: false,
            valid_cost_lines: false,
            cost_basis: "subscription_unallocated",
            cost_provenance: nil
          },
          %{
            cost_usd: Decimal.new(5),
            has_cost_lines: false,
            valid_cost_lines: false,
            cost_basis: nil,
            cost_provenance: nil
          }
        ] do
      assert Accounting.metrics(own, [Map.merge(r, attrs)])["associated_cost_usd"] == nil
    end

    priced =
      Map.merge(r, %{
        cost_usd: Decimal.new("0.02"),
        has_cost_lines: false,
        valid_cost_lines: false,
        cost_basis: "amortized_observed",
        cost_provenance: "amortized",
        unpriced: false
      })

    m = Accounting.metrics(own, [priced])
    assert m["associated_cost_usd"] == "0.02"
    assert m["associated_cost_provenance"] == %{"amortized" => 1}
  end

  test "cross-project positions cannot select denominator or prices", ctx do
    foreign = EfficiencyFixtures.seed()
    assert Accounting.requests(ctx.scope, ctx.f.project.id, positions(foreign.ids)) == []
  end

  test "missing cache tier or input cost exceeding a recorded total is unqualified", ctx do
    Repo.update_all(from(r in RequestRecord, where: r.id in ^ctx.f.ids),
      set: [cost_usd: Decimal.new("0.01")]
    )

    assert metrics(ctx)["attributable_cost_reasons"] == %{"input_price_incomplete" => 4}

    for id <- ctx.f.ids do
      price(id)
      r = Repo.get!(RequestRecord, id)

      Repo.update_all(from(q in RequestRecord, where: q.id == ^id),
        set: [usage: Map.put(r.usage, "cache_read_tokens", 10)]
      )
    end

    assert metrics(ctx)["attributable_cost_reasons"] == %{"input_price_incomplete" => 4}
  end

  defp input_content(ids) do
    hashes =
      from b in "request_input_blocks",
        where: b.gateway_request_id in type(^ids, {:array, :binary_id}),
        select: b.block_hash

    from c in ContentBlock, where: c.hash in subquery(hashes)
  end

  defp count_inputs(ids),
    do: Repo.update_all(input_content(ids), set: [token_len: 100, tokenizer: @tokenizer])

  defp shared_preamble(f) do
    query = Sequence.input_query(hd(f.ids))

    block =
      Repo.one!(
        from b in query,
          join: c in ContentBlock,
          on: c.hash == b.block_hash,
          where: b.position == 0,
          select: c
      )

    assert block.block_type == "text"
    assert block.content =~ "Use this reference to complete the task."
    assert_shared(f.ids, block.hash)
    block
  end

  defp shared_result(f) do
    block = Repo.one!(from c in input_content([hd(f.ids)]), where: c.block_type == "tool_result")
    assert_shared(f.ids, block.hash)
    block
  end

  defp assert_shared(ids, hash) do
    assert Repo.one(
             from b in "request_input_blocks",
               where:
                 b.gateway_request_id in type(^ids, {:array, :binary_id}) and
                   b.block_hash == ^hash,
               select: count(b.gateway_request_id, :distinct)
           ) == length(ids)
  end

  defp unrelated_block(raw) do
    [block] = Blocks.walk(%{"messages" => [%{"role" => "user", "content" => [raw]}]})

    Repo.insert!(%ContentBlock{
      hash: block.hash,
      block_hash_version: Blocks.hash_version(),
      block_type: block.block_type,
      section: Atom.to_string(block.section),
      first_seen_at: DateTime.utc_now(),
      char_len: block.char_len,
      byte_len: block.byte_len,
      token_len: 777,
      tokenizer: "unrelated/tokenizer@abcdef012345",
      content: Jason.encode!(block.canonical),
      content_omitted: false
    })
  end

  # Copies each stored column directly. A jsonb round-trip of these wide rows
  # costs about 10ms each, so 501 clones approached the 10s statement timeout
  # that key projection leaves on the sandbox transaction.
  defp clone_requests(original, count) do
    ids = for _ <- 1..count, do: Ecto.UUID.generate()
    params = [Ecto.UUID.dump!(original), Enum.map(ids, &Ecto.UUID.dump!/1)]
    fresh_key = "convert_to(fresh.id::text,'UTF8')"

    clone_rows(
      "gateway_requests",
      "id",
      %{
        "id" => "fresh.id",
        "idempotency_key" => fresh_key,
        "row_hash" => fresh_key,
        "chain_id" => "fresh.id::text"
      },
      params
    )

    clone_rows(
      "block_sequences",
      "gateway_request_id",
      %{"gateway_request_id" => "fresh.id"},
      params
    )

    clone_rows(
      "raw_captures",
      "gateway_request_id",
      %{"id" => "gen_random_uuid()", "gateway_request_id" => "fresh.id"},
      params
    )

    ids
  end

  defp clone_rows(table, key, overrides, params) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT column_name FROM information_schema.columns
        WHERE table_schema=current_schema() AND table_name=$1 ORDER BY ordinal_position
        """,
        [table]
      )

    columns = Enum.map(rows, fn [column] -> column end)
    names = Enum.map_join(columns, ",", &~s("#{&1}"))
    values = Enum.map_join(columns, ",", &Map.get(overrides, &1, ~s(source."#{&1}")))

    Repo.query!(
      """
      INSERT INTO #{table} (#{names}) SELECT #{values}
      FROM #{table} source CROSS JOIN unnest($2::uuid[]) fresh(id) WHERE source.#{key}=$1
      """,
      params
    )
  end

  defp metrics(ctx) do
    {positions, requests} = read(ctx)
    Accounting.metrics(positions, requests)
  end

  defp read(ctx) do
    positions = positions(ctx.f.ids)
    {positions, Accounting.requests(ctx.scope, ctx.f.project.id, positions)}
  end

  defp positions(ids) do
    Repo.all(
      from b in "request_input_blocks",
        join: c in ContentBlock,
        on: c.hash == b.block_hash,
        where:
          b.gateway_request_id in type(^ids, {:array, :binary_id}) and
            c.block_type == "tool_result",
        select: %{
          request_id: type(b.gateway_request_id, :binary_id),
          position: b.position,
          block_hash: b.block_hash,
          local_tokens: c.token_len,
          tokenizer: c.tokenizer
        }
    )
  end

  defp price(id) do
    n =
      Repo.one(
        from b in "request_input_blocks",
          where: b.gateway_request_id == type(^id, :binary_id),
          select: count()
      ) * 100

    Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
      set: [
        total_input_tokens: n,
        usage: %{"input_tokens" => n, "input_includes_cached" => false},
        cost_line_items: [line("input", n, "0.10"), line("output", 50, "0.20")],
        cost_usd: Decimal.new("0.30"),
        cost_provenance: "catalog",
        unpriced: false
      ]
    )
  end

  defp line(tier, tokens, usd),
    do: %{
      "usage_type" => tier,
      "tokens" => tokens,
      "usd" => usd,
      "row_id" => Ecto.UUID.generate()
    }
end
