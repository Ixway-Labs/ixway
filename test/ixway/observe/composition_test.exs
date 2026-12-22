defmodule Ixway.Observe.CompositionTest do
  @moduledoc """
  The cross-session composition, and the conservation it must not lose.

  One assertion carries the module: Σ buckets == Σ live attributions, with
  `other` as the total-preserving catch-all — the rule that the
  aggregate view may never quietly drop tokens. The rest pins the parts that
  earn their keep on this corpus: tool definitions and results are named, and
  the flame projection restates the same numbers rather than recomputing
  them.
  """

  use Ixway.DataCase, async: true, group: :corpus

  import Ixway.Observe.Coerce, only: [to_integer: 1]

  alias Ixway.Observe.{
    Composition,
    ContentBlock,
    Message,
    RequestRecord,
    TokenAttribution,
    ToolCall
  }

  alias Ixway.Pricing
  alias Ixway.Query.Filter
  alias Ixway.TreeCorpus

  test "the breakdown conserves every live attribution" do
    TreeCorpus.seed_and_derive()

    breakdown = Composition.breakdown()

    truth =
      Repo.one(
        from a in TokenAttribution,
          where: is_nil(a.superseded_by),
          select: coalesce(sum(a.tokens), 0)
      )
      |> to_integer()

    assert breakdown.total == truth
    assert breakdown.total > 0
    assert breakdown.total == breakdown.buckets |> Enum.map(& &1.tokens) |> Enum.sum()

    # Exact tokens are a subset of tokens, bucket by bucket.
    for bucket <- breakdown.buckets do
      assert bucket.exact_tokens <= bucket.tokens
    end
  end

  test "tool buckets carry named children, results named through the pairing" do
    TreeCorpus.seed_and_derive()

    breakdown = Composition.breakdown()
    by_key = Map.new(breakdown.buckets, &{&1.key, &1})

    defs = Map.fetch!(by_key, "tool_defs")
    assert defs.children != []
    assert Enum.all?(defs.children, &is_binary(&1.name))

    # tool_result blocks carry no name of their own — the child name can only
    # arrive through the tool_calls pairing (ADR-0026), so a named result
    # child proves that join fired.
    results = Map.fetch!(by_key, "tool_results")
    child_names = Enum.map(results.children, & &1.name)
    assert "Bash" in child_names

    # Children never exceed their bucket, and are sorted largest-first.
    for bucket <- breakdown.buckets do
      named = bucket.children |> Enum.map(& &1.tokens) |> Enum.sum()
      assert named <= bucket.tokens

      tokens = Enum.map(bucket.children, & &1.tokens)
      assert tokens == Enum.sort(tokens, :desc)
    end
  end

  test "the flame projection restates the breakdown exactly" do
    TreeCorpus.seed_and_derive()

    breakdown = Composition.breakdown()
    nodes = Composition.flame(breakdown)

    root = Enum.find(nodes, &(&1.depth == 0))
    assert root.total_tokens == breakdown.total

    level1 = Enum.filter(nodes, &(&1.depth == 1))
    assert Enum.map(level1, & &1.name) == Enum.map(breakdown.buckets, & &1.label)
    assert level1 |> Enum.map(& &1.total_tokens) |> Enum.sum() == breakdown.total

    # Within a bucket node, self + named children == the bucket total, so the
    # graph's containment reading is the table's arithmetic.
    for node <- level1 do
      children = Enum.filter(nodes, &(&1.parent_id == node.id))
      named = children |> Enum.map(& &1.total_tokens) |> Enum.sum()
      assert node.self_tokens + named == node.total_tokens
    end
  end

  test "a window excludes traffic outside it" do
    TreeCorpus.seed_and_derive()

    future = DateTime.add(DateTime.utc_now(), 3650, :day)
    assert Composition.breakdown(from: future).total == 0
    assert Composition.breakdown(from: future).buckets == []

    assert Composition.breakdown(to: future).total == Composition.breakdown().total
  end

  test "model scoping narrows to the resolved model" do
    TreeCorpus.seed_and_derive()

    model =
      Repo.one!(
        from r in "gateway_requests",
          where: not is_nil(r.attribution_budget),
          limit: 1,
          select: r.resolved_model
      )

    assert Composition.breakdown(model: model).total > 0
    assert Composition.breakdown(model: "no-such-model").total == 0
    assert Composition.spend(model: "no-such-model").buckets == []
  end

  test "provider tier evidence is distinct, bounded and excludes requests outside the selected bucket" do
    TreeCorpus.seed_and_derive()

    [included, excluded | _] =
      Repo.all(
        from(a in TokenAttribution,
          where: a.tokens > 0 and is_nil(a.superseded_by),
          distinct: true,
          select: a.gateway_request_id
        )
      )

    Repo.update_all(RequestRecord, set: [request_class: "main"])

    meters = [
      usage: %{
        "input_tokens" => 130,
        "output_tokens" => 20,
        "cache_read_tokens" => 100,
        "input_includes_cached" => true
      },
      total_input_tokens: 130,
      cost_line_items: [
        %{"usage_type" => "input", "tokens" => 30, "usd" => "0.003"},
        %{"usage_type" => "output", "tokens" => 20, "usd" => "0.004"},
        %{"usage_type" => "cache_read", "tokens" => 100, "usd" => "0.001"}
      ]
    ]

    Repo.update_all(from(r in RequestRecord, where: r.id in ^[included, excluded]), set: meters)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^included),
      set: [request_class: "utility"]
    )

    filter = Filter.put(Filter.new(:requests), {:bucket, :eq, "utility"})

    # Input is the whole of input — uncached plus cache reads — and prices
    # at both of those tiers; each part prices at its own.
    for {key, tokens, amount} <- [
          {"input", 130, "0.004"},
          {"uncached_input", 30, "0.003"},
          {"cache_read", 100, "0.001"},
          {"output", 20, "0.004"}
        ] do
      detail = Composition.usage_detail(key, [filter: filter], 999)
      assert detail.total == 1
      assert detail.page == 1
      assert [%{id: ^included, tokens: ^tokens, usd: usd}] = detail.rows
      assert Decimal.equal?(usd, amount)
      assert [%{priced_tokens: priced_tokens}] = detail.rows
      assert is_integer(priced_tokens)
      assert priced_tokens == tokens
      refute Enum.any?(detail.rows, &(&1.id == excluded))
    end

    # No write tier was reported: the meter is unknown, never a zero.
    assert %{rows: [%{id: ^included, tokens: nil, usd: nil, priced_tokens: nil}]} =
             Composition.usage_detail("cache_write", filter: filter)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^included),
      set: [
        cost_line_items: [%{"usage_type" => "cache_read", "tokens" => 25, "usd" => "0.00025"}]
      ]
    )

    assert %{rows: [%{tokens: 100, priced_tokens: 25}]} =
             Composition.usage_detail("cache_read", filter: filter)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^included),
      set: [usage: nil, total_input_tokens: nil, cost_line_items: nil]
    )

    assert %{rows: [%{tokens: nil, usd: nil, priced_tokens: nil}]} =
             Composition.usage_detail("cache_read", filter: filter)

    request = Repo.get!(RequestRecord, included)

    attribution =
      Repo.one!(
        from(a in TokenAttribution,
          where: a.gateway_request_id == ^included and a.tokens > 0 and is_nil(a.superseded_by),
          limit: 1
        )
      )

    for index <- 1..26 do
      id = Ecto.UUID.generate()

      request
      |> Map.take(RequestRecord.__schema__(:fields))
      |> Map.merge(%{
        id: id,
        chain_id: "tier-page-#{index}-#{id}",
        idempotency_key: :crypto.hash(:sha256, id),
        row_hash: :crypto.hash(:sha256, "row-#{id}")
      })
      |> then(&struct!(RequestRecord, &1))
      |> Repo.insert!()

      attribution
      |> Map.take(TokenAttribution.__schema__(:fields))
      |> Map.merge(%{id: Ecto.UUID.generate(), gateway_request_id: id})
      |> then(&struct!(TokenAttribution, &1))
      |> Repo.insert!()
    end

    first_page = Composition.usage_detail("cache_read", [filter: filter], 1)
    last_page = Composition.usage_detail("cache_read", [filter: filter], 2)
    assert first_page.total == 27
    assert length(first_page.rows) == 25
    assert length(last_page.rows) == 2

    assert MapSet.disjoint?(
             MapSet.new(first_page.rows, & &1.id),
             MapSet.new(last_page.rows, & &1.id)
           )
  end

  test "Input is total input under either accounting, and the parts neither overlap nor drop it" do
    TreeCorpus.seed_and_derive()

    ids =
      Repo.all(
        from a in TokenAttribution,
          where: a.tokens > 0 and is_nil(a.superseded_by),
          distinct: true,
          select: a.gateway_request_id
      )

    [inclusive, anthropic, unreported | _] = ids

    Repo.update_all(from(r in RequestRecord, where: r.id in ^ids),
      set: [usage: nil, total_input_tokens: nil, cost_line_items: nil]
    )

    # OpenAI-style: `input_tokens` already includes the 100 read from cache.
    inclusive_usage = %{
      "input_tokens" => 130,
      "output_tokens" => 20,
      "cache_read_tokens" => 100,
      "input_includes_cached" => true
    }

    # Anthropic-style: `input_tokens` is only the uncached remainder; the
    # cache traffic is much larger and reported beside it.
    anthropic_usage = %{
      "input_tokens" => 30,
      "output_tokens" => 5,
      "cache_read_tokens" => 90_000,
      "cache_write_5m_tokens" => 4_000,
      "cache_write_1h_tokens" => 1_000,
      "input_includes_cached" => false
    }

    Repo.update_all(from(r in RequestRecord, where: r.id == ^inclusive),
      set: [
        usage: inclusive_usage,
        total_input_tokens: Pricing.total_input(inclusive_usage),
        cost_line_items: [
          %{"usage_type" => "input", "tokens" => 30, "usd" => "0.003"},
          %{"usage_type" => "output", "tokens" => 20, "usd" => "0.004"},
          %{"usage_type" => "cache_read", "tokens" => 100, "usd" => "0.001"}
        ]
      ]
    )

    Repo.update_all(from(r in RequestRecord, where: r.id == ^anthropic),
      set: [usage: anthropic_usage, total_input_tokens: Pricing.total_input(anthropic_usage)]
    )

    [input, uncached, read, write, output] =
      Composition.usage_breakdown(request_ids: [inclusive, anthropic, unreported])

    assert Enum.map([input, uncached, read, write, output], &{&1.key, &1.role}) == [
             {"input", :total},
             {"uncached_input", :part},
             {"cache_read", :part},
             {"cache_write", :part},
             {"output", :part}
           ]

    # The raw meters sum to 160; Input is what was actually sent.
    assert input.tokens ==
             Pricing.total_input(inclusive_usage) + Pricing.total_input(anthropic_usage)

    assert input.tokens == 130 + 95_030
    assert uncached.tokens == 30 + 30
    assert read.tokens == 100 + 90_000
    assert write.tokens == 5_000
    assert input.tokens == uncached.tokens + read.tokens + write.tokens
    assert output.tokens == 25

    # The request that reported no usage contributes nothing, and is counted
    # as an unknown meter rather than as a zero.
    assert input.requests == 3
    assert input.unknown_tokens == 1
    assert uncached.unknown_tokens == 1
    # The inclusive request reported no write tier at all.
    assert write.unknown_tokens == 2

    assert Decimal.equal?(uncached.usd, Decimal.new("0.003"))
    assert Decimal.equal?(input.usd, Decimal.new("0.004"))
    assert uncached.unpriced == 2

    [unknown | _] = Composition.usage_breakdown(request_ids: [unreported])
    assert unknown.tokens == nil
    assert unknown.usd == nil
    assert unknown.unknown_tokens == 1
  end

  test "Input is known from an inclusive meter; a missing cache meter stays unknown, a zero is known" do
    TreeCorpus.seed_and_derive()

    request =
      Repo.one!(
        from a in TokenAttribution, where: a.tokens > 0, limit: 1, select: a.gateway_request_id
      )

    for {cache, uncached_count, read_count, unknown} <- [
          {%{}, 130, nil, 1},
          {%{"cache_read_tokens" => nil}, 130, nil, 1},
          {%{"cache_read_tokens" => 0}, 130, 0, 0},
          {%{"cache_read_tokens" => 100}, 30, 100, 0}
        ] do
      usage = Map.merge(%{"input_tokens" => 130, "input_includes_cached" => true}, cache)

      Repo.update_all(from(r in RequestRecord, where: r.id == ^request),
        set: [usage: usage, total_input_tokens: 130]
      )

      [input, uncached, read | _] = Composition.usage_breakdown(request_ids: [request])
      assert input.tokens == 130
      assert input.unknown_tokens == 0
      assert uncached.tokens == uncached_count
      assert uncached.tokens == Pricing.uncached_input(usage)
      assert read.tokens == read_count
      assert read.unknown_tokens == unknown
    end

    Repo.update_all(from(r in RequestRecord, where: r.id == ^request),
      set: [
        usage: %{
          "input_tokens" => 30,
          "cache_write_tokens" => 10,
          "input_includes_cached" => false
        },
        total_input_tokens: 40
      ]
    )

    [input, uncached, read, write, _output] = Composition.usage_breakdown(request_ids: [request])
    assert input.tokens == 40
    assert uncached.tokens == 30
    assert write.tokens == 10
    assert write.unknown_tokens == 0
    assert read.tokens == nil
    assert read.unknown_tokens == 1
  end

  test "aggregating activation rows preserves attributed tokens and their per-request prices" do
    TreeCorpus.seed_and_derive()

    expected =
      Repo.one!(
        from a in TokenAttribution,
          where: is_nil(a.superseded_by) and a.tokens > 0,
          select: sum(a.tokens)
      )

    Repo.update_all(ContentBlock,
      set: [invoked_kind: "workflow", invoked_name: "grouped-activation"]
    )

    Repo.update_all(RequestRecord,
      set: [
        cost_line_items: [
          %{"usage_type" => "input", "tokens" => 100, "usd" => "1.00"},
          %{"usage_type" => "output", "tokens" => 100, "usd" => "1.00"}
        ]
      ]
    )

    {special_request, special_tokens} =
      Repo.one!(
        from a in TokenAttribution,
          where: is_nil(a.superseded_by) and a.tokens > 0,
          group_by: a.gateway_request_id,
          limit: 1,
          select: {a.gateway_request_id, sum(a.tokens)}
      )

    Repo.update_all(from(r in RequestRecord, where: r.id == ^special_request),
      set: [
        cost_line_items: [
          %{"usage_type" => "input", "tokens" => 100, "usd" => "2.00"},
          %{"usage_type" => "output", "tokens" => 100, "usd" => "2.00"}
        ]
      ]
    )

    assert [
             %{
               kind: "workflow",
               name: "grouped-activation",
               tokens: ^expected,
               usd: usd,
               unpriced_tokens: 0
             }
           ] = Composition.invocations()

    assert Decimal.equal?(usd, Decimal.mult(Decimal.new("0.01"), expected + special_tokens))
  end

  test "partial fresh input pricing reports known spend and incomplete coverage" do
    TreeCorpus.seed_and_derive()

    request =
      Repo.one!(
        from a in TokenAttribution, where: a.tokens > 0, limit: 1, select: a.gateway_request_id
      )

    Repo.update_all(from(r in RequestRecord, where: r.id == ^request),
      set: [
        usage: %{
          "input_tokens" => 30,
          "cache_write_tokens" => 10,
          "input_includes_cached" => false
        },
        total_input_tokens: 40,
        cost_line_items: [%{"usage_type" => "input", "tokens" => 30, "usd" => "0.003"}]
      ]
    )

    [input, uncached, _read, write, _output] = Composition.usage_breakdown(request_ids: [request])
    assert input.tokens == 40
    assert Decimal.equal?(input.usd, Decimal.new("0.003"))
    assert input.unpriced == 1
    # The uncached tier is fully priced; the write tier has no price at all.
    assert uncached.tokens == 30
    assert uncached.unpriced == 0
    assert write.tokens == 10
    assert write.usd == nil
    assert write.unpriced == 1
  end

  test "invocation content keeps unknown prices and excludes results whose activation is outside scope" do
    TreeCorpus.seed_and_derive()

    call =
      Repo.one!(from t in ToolCall, where: not is_nil(t.result_block_hash), limit: 1)

    first_request =
      Repo.one!(
        from m in Message,
          where: m.id == ^call.use_message_id,
          select: m.first_request_id
      )

    Repo.update_all(from(t in ToolCall, where: t.id == ^call.id),
      set: [invoked_kind: "skill", invoked_name: "scoped-skill"]
    )

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^call.use_block_hash),
      set: [invoked_kind: "skill", invoked_name: "scoped-skill"]
    )

    assert [%{name: "scoped-skill", tokens: tokens, usd: nil, unpriced_tokens: unpriced}] =
             Composition.invocations()

    assert tokens > 0
    assert unpriced == tokens
    assert Composition.invocations(model: "no-such-model") == []

    remaining =
      Repo.all(from r in RequestRecord, where: r.id != ^first_request, select: r.id)

    result_only = Filter.new(:requests) |> Filter.put({:bucket, :eq, "tool_results"})

    assert [%{name: "scoped-skill", tokens: result_tokens}] =
             Composition.invocations(filter: result_only)

    assert result_tokens > 0 and result_tokens < tokens

    # The original fixture charges both halves to the first request. Move the
    # result so it stays visible when the activation falls outside the scope.
    result =
      from a in TokenAttribution,
        where: a.block_hash == ^call.result_block_hash and a.agent_id == ^call.agent_id,
        where: is_nil(a.superseded_by) and a.tokens > 0

    {moved, _} = Repo.update_all(result, set: [gateway_request_id: hd(remaining)])
    assert moved > 0
    assert [%{name: "scoped-skill", tokens: ^tokens}] = Composition.invocations()
    assert Composition.invocations(request_ids: remaining, filter: result_only) == []
  end

  test "by_agent splits the same total by who consumed it" do
    TreeCorpus.seed_and_derive()

    slices = Composition.by_agent()
    kinds = Enum.map(slices, & &1.kind)

    # The corpus has a main loop, a spawned subagent, and utility/compaction
    # attributions that belong to no thread — all three must appear, in that
    # order, and nothing may be dropped on the way.
    assert kinds == ["main", "subagent", "outside any thread"]
    assert slices |> Enum.map(& &1.tokens) |> Enum.sum() == Composition.breakdown().total

    subagent = Enum.find(slices, &(&1.kind == "subagent"))
    assert subagent.agents == 1
    assert subagent.tokens > 0
  end

  describe "by_invocation/1" do
    defp total_of(slices), do: slices |> Enum.map(& &1.tokens) |> Enum.sum()

    # Marks every Bash call as run under a skill, and one positive-token block
    # no call owns as that skill's injected text. The corpus also has live
    # zero-token attributions, which cannot exercise the skill-text split.
    defp attribute_corpus! do
      Repo.update_all(
        from(t in Ixway.Observe.ToolCall, where: t.tool_name == "Bash"),
        set: [
          attributed_kind: "skill",
          attributed_name: "line-stats",
          attributed_source: "turn",
          attributed_confidence: "medium"
        ]
      )

      hash =
        Repo.one!(
          from a in TokenAttribution,
            join: c in Ixway.Observe.ContentBlock,
            on: c.hash == a.block_hash,
            where:
              is_nil(a.superseded_by) and a.tokens > 0 and is_nil(c.invoked_kind) and
                c.hash not in subquery(
                  from t in Ixway.Observe.ToolCall,
                    where: not is_nil(t.use_block_hash),
                    select: t.use_block_hash
                ) and
                c.hash not in subquery(
                  from t in Ixway.Observe.ToolCall,
                    where: not is_nil(t.result_block_hash),
                    select: t.result_block_hash
                ),
            order_by: [asc: c.hash],
            limit: 1,
            select: c.hash
        )

      Repo.update_all(from(c in Ixway.Observe.ContentBlock, where: c.hash == ^hash),
        set: [invoked_kind: "skill_body", invoked_name: "line-stats"]
      )

      hash
    end

    test "the skill-text fixture skips live zero-token blocks" do
      TreeCorpus.seed_and_derive()
      zero_hash = attribute_corpus!()

      Repo.update_all(from(a in TokenAttribution, where: a.block_hash == ^zero_hash),
        set: [tokens: 0]
      )

      Repo.update_all(from(c in ContentBlock, where: c.hash == ^zero_hash),
        set: [invoked_kind: nil, invoked_name: nil]
      )

      assert attribute_corpus!() != zero_hash
      slices = Composition.by_invocation()
      assert Enum.find(slices, &(&1.name == "line-stats")).skill_text_tokens > 0
      assert total_of(slices) == Composition.breakdown().total
    end

    test "with nothing attributed, everything is the remainder" do
      TreeCorpus.seed_and_derive()
      # Derivation attributes the corpus's typed subagent; start from none.
      Repo.update_all(Ixway.Observe.ToolCall,
        set: [
          attributed_kind: nil,
          attributed_name: nil,
          attributed_source: nil,
          attributed_confidence: nil
        ]
      )

      assert [%{kind: nil, name: nil, skill_text_tokens: 0} = rest] = Composition.by_invocation()
      assert rest.tokens == Composition.breakdown().total
    end

    test "calls and skill text take their skill, the rest is the remainder, and the split conserves" do
      TreeCorpus.seed_and_derive()
      attribute_corpus!()

      slices = Composition.by_invocation()
      assert total_of(slices) == Composition.breakdown().total

      assert %{kind: "skill", tokens: tokens, skill_text_tokens: text} =
               Enum.find(slices, &(&1.name == "line-stats"))

      assert text > 0
      assert tokens > text, "the Bash calls' use and result tokens count toward the skill"

      remainder = List.last(slices)
      assert %{kind: nil, name: nil} = remainder
      assert remainder.tokens > 0
    end

    test "a block hash named by several call rows is counted once" do
      TreeCorpus.seed_and_derive()
      attribute_corpus!()
      call = Repo.one!(from t in Ixway.Observe.ToolCall, where: t.tool_name == "Bash", limit: 1)
      before = Composition.by_invocation()

      # The same call absorbed again under another row, as a second agent's
      # copy would be.
      copy = %{call | id: Ecto.UUID.generate(), tool_use_id: call.tool_use_id <> "-copy"}
      Repo.insert!(Ecto.put_meta(copy, state: :built))

      assert Composition.by_invocation() == before
      assert total_of(Composition.by_invocation()) == Composition.breakdown().total
    end

    test "conserves under a session scope and a window" do
      TreeCorpus.seed_and_derive()
      attribute_corpus!()

      session_id =
        Repo.one!(
          from t in Ixway.Observe.ToolCall,
            where: t.tool_name == "Bash",
            limit: 1,
            select: type(t.session_id, Ecto.UUID)
        )

      scoped = Composition.by_invocation(session_id: session_id)
      assert total_of(scoped) == Composition.breakdown(session_id: session_id).total
      assert total_of(scoped) > 0

      future = DateTime.add(DateTime.utc_now(), 3650, :day)
      assert Composition.by_invocation(from: future) == []
    end
  end

  test "tool_detail names the sessions behind a tool, with its calls" do
    session_id = TreeCorpus.seed_and_derive()

    detail = Composition.tool_detail("Bash")

    assert detail.total_tokens > 0
    assert [row | _rest] = detail.sessions
    assert row.session_id == session_id
    assert row.tokens > 0

    # Calls and errors come from the pairing, scoped to the same sessions.
    bash_calls =
      Repo.aggregate(
        from(t in ToolCall, where: t.tool_name == "Bash"),
        :count
      )

    assert row.calls == bash_calls
    assert row.errors == 0
    assert row.unknown == 0

    # A result in no convention that states its outcome is counted as such,
    # never folded into the calls that did not fail (ADR-0285).
    Repo.update_all(
      from(t in ToolCall,
        where: t.tool_name == "Bash" and not is_nil(t.result_block_hash)
      ),
      set: [is_error: nil]
    )

    assert [%{unknown: unknown, errors: 0} | _rest] = Composition.tool_detail("Bash").sessions
    assert unknown > 0

    # The sessions sum to the tool's total — nothing elided silently here,
    # one session cannot overflow the shown set.
    assert detail.elided == nil
    assert detail.sessions |> Enum.map(& &1.tokens) |> Enum.sum() == detail.total_tokens

    assert Composition.tool_detail("NoSuchTool").sessions == []
  end

  test "session and request scoping narrow the same query, not a second one" do
    session_id = TreeCorpus.seed_and_derive()

    whole = Composition.breakdown()
    assert Composition.breakdown(session_id: session_id) == whole

    one_id =
      Repo.one!(
        from r in "gateway_requests",
          where: not is_nil(r.attribution_budget),
          order_by: [desc: r.attribution_budget],
          limit: 1,
          select: type(r.id, Ecto.UUID)
      )

    narrowed = Composition.breakdown(session_id: session_id, request_ids: [one_id])
    assert narrowed.total > 0
    assert narrowed.total < whole.total
  end

  describe "spend/1" do
    test "without price provenance every dollar is unknown, never zero" do
      TreeCorpus.seed_and_derive()

      spend = Composition.spend()

      assert spend.total_usd == nil
      assert spend.priced_tokens == 0
      assert spend.unpriced_tokens > 0
      assert spend.unpriced_requests > 0
      assert Enum.all?(spend.buckets, &is_nil(&1.usd))

      # Same partition as the token breakdown: nothing dropped on the way to
      # dollars.
      assert spend.unpriced_tokens == Composition.breakdown().total
    end

    test "a priced request contributes at its own recorded rates" do
      TreeCorpus.seed_and_derive()

      request_id =
        Repo.one!(
          from r in "gateway_requests",
            where: not is_nil(r.attribution_budget),
            order_by: [desc: r.attribution_budget],
            limit: 1,
            select: type(r.id, Ecto.UUID)
        )

      # Fresh tiers: $3.00 over 2,000 tokens → $0.0015/token. Output: $1.00
      # over 500 → $0.002/token. Cache reads are deliberately present and
      # deliberately excluded from the fresh rate — they are replay's money.
      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
        set: [
          cost_line_items: [
            %{"usage_type" => "input", "tokens" => 1000, "usd" => "1.00"},
            %{"usage_type" => "cache_write_5m", "tokens" => 1000, "usd" => "2.00"},
            %{"usage_type" => "cache_read", "tokens" => 90_000, "usd" => "27.00"},
            %{"usage_type" => "output", "tokens" => 500, "usd" => "1.00"}
          ]
        ]
      )

      {input_tokens, output_tokens} = attributed_by_direction(request_id)
      assert input_tokens > 0

      expected =
        Decimal.add(
          Decimal.mult(Decimal.new("0.0015"), input_tokens),
          Decimal.mult(Decimal.new("0.002"), output_tokens)
        )

      spend = Composition.spend()

      assert Decimal.equal?(spend.total_usd, expected)
      assert spend.priced_tokens == input_tokens + output_tokens
      assert spend.unpriced_tokens == Composition.breakdown().total - spend.priced_tokens
    end

    test "unknown money ranks below known money, never above it" do
      TreeCorpus.seed_and_derive()

      # The corpus's Bash calls ride requests from :08 onward and its Agent
      # spawn call rides an earlier one, so pricing the tail gives the
      # tool-call buckets one priced child and one unpriced — the mix a
      # single priced request never produces, and the only shape the ordering
      # bug shows up in.
      Repo.update_all(
        from(r in "gateway_requests", where: r.requested_at >= ^~U[2026-08-03 20:00:08.000000Z]),
        set: [
          cost_line_items: [
            %{"usage_type" => "input", "tokens" => 1000, "usd" => "1.00"},
            %{"usage_type" => "output", "tokens" => 500, "usd" => "1.00"}
          ]
        ]
      )

      buckets = Composition.spend().buckets

      mixed =
        Enum.filter(buckets, fn bucket ->
          Enum.any?(bucket.children, &is_nil(&1.usd)) and
            Enum.any?(bucket.children, &(not is_nil(&1.usd)))
        end)

      assert mixed != [], "the fixture no longer produces a bucket with mixed pricing"

      # Sorting on `{usd_or_nil, tokens}` and reversing did the opposite of
      # what the column header claims: `nil` is an atom, atoms outrank every
      # number in Erlang term order, so every UNPRICED component floated above
      # the most expensive priced one.
      for bucket <- buckets do
        priced? = Enum.map(bucket.children, &(not is_nil(&1.usd)))

        assert priced? == Enum.sort(priced?, :desc),
               "#{bucket.key}: unpriced children outrank priced ones"

        usd = for child <- bucket.children, child.usd, do: Decimal.to_float(child.usd)
        assert usd == Enum.sort(usd, :desc)
      end
    end
  end

  describe "tool_detail/2 scoping" do
    test "calls answer over the same window the tokens do" do
      TreeCorpus.seed_and_derive()

      whole = Composition.tool_detail("Bash")
      assert [row] = whole.sessions
      assert row.tokens > 0
      assert row.calls == 4

      # The corpus's four Bash calls ride requests at :06, :07, :08 and :09.
      # A window opening at :08 still holds Bash tokens — so the session is
      # in scope and the row is drawn — but only two of its calls. Unscoped,
      # the same row put an all-time call count beside a windowed token
      # count and invited the reader to divide one by the other.
      narrowed = Composition.tool_detail("Bash", from: ~U[2026-08-03 20:00:08.000000Z])

      assert [narrowed_row] = narrowed.sessions
      assert narrowed_row.tokens > 0
      assert narrowed_row.tokens < row.tokens
      assert narrowed_row.calls == 2

      # A window that contains everything answers exactly as the unscoped read
      # does — the scope narrows, it does not re-derive.
      past = DateTime.add(DateTime.utc_now(), -3650, :day)
      assert Composition.tool_detail("Bash", from: past) == whole
    end
  end

  defp attributed_by_direction(request_id) do
    rows =
      Repo.all(
        from a in TokenAttribution,
          where:
            type(a.gateway_request_id, Ecto.UUID) == ^request_id and
              is_nil(a.superseded_by),
          group_by: a.direction,
          select: {a.direction, coalesce(sum(a.tokens), 0)}
      )
      |> Map.new(fn {direction, sum} -> {direction, to_integer(sum)} end)

    {Map.get(rows, "input", 0), Map.get(rows, "output", 0)}
  end

  describe "exactness counts every measured method" do
    test "a method that names a measured count is exact, not an estimate" do
      TreeCorpus.seed_and_derive()

      row =
        Repo.one!(
          from a in TokenAttribution,
            where: is_nil(a.superseded_by) and a.method == "estimate" and a.tokens > 0,
            limit: 1
        )

      before = exact_total(Composition.breakdown())

      # `image_formula` is closed-form from the image's dimensions — measured,
      # not apportioned. It, `cache_zone_exact` and the L2 `count_tokens` pin
      # were all missing from the filter, so "measured exactly" read 0% on
      # buckets that had in fact been measured.
      for method <- ~w(image_formula cache_zone_exact count_tokens) do
        Repo.update_all(
          from(a in TokenAttribution, where: a.id == ^row.id),
          set: [method: method]
        )

        assert exact_total(Composition.breakdown()) == before + row.tokens,
               "#{method} must count as exact"
      end
    end

    defp exact_total(breakdown),
      do: breakdown.buckets |> Enum.map(& &1.exact_tokens) |> Enum.sum()
  end

  describe "group_children/1" do
    test "server-qualified names collapse under their server, builtins stay loose" do
      children = [
        child("mcp__chrome__computer", 100),
        child("mcp__chrome__navigate", 50),
        child("mcp__linear__issues", 200),
        child("Bash", 400)
      ]

      groups = Composition.group_children(children)

      assert Enum.map(groups, & &1.label) == ["Bash", "linear", "chrome"]

      chrome = Enum.find(groups, &(&1.label == "chrome"))
      assert chrome.server == "chrome"
      assert chrome.tokens == 150
      assert chrome.exact_tokens == 15
      # Nested rows drop the prefix they are now filed under, and keep the
      # wire name a drill has to address them by.
      assert Enum.map(chrome.children, & &1.label) == ["computer", "navigate"]

      assert Enum.map(chrome.children, & &1.name) == [
               "mcp__chrome__computer",
               "mcp__chrome__navigate"
             ]

      bash = Enum.find(groups, &(&1.label == "Bash"))
      assert bash.server == nil
      assert bash.children == []
    end

    test "grouping conserves: no name is dropped and no token moves" do
      children =
        for i <- 1..20,
            do: child(if(rem(i, 3) == 0, do: "Builtin#{i}", else: "mcp__s#{rem(i, 4)}__t#{i}"), i)

      groups = Composition.group_children(children)

      assert Enum.map(groups, & &1.tokens) |> Enum.sum() ==
               Enum.map(children, & &1.tokens) |> Enum.sum()

      flattened =
        Enum.flat_map(groups, fn
          %{children: []} = group -> [group.label]
          group -> Enum.map(group.children, & &1.name)
        end)

      assert Enum.sort(flattened) == Enum.sort(Enum.map(children, & &1.name))
    end

    test "a name that only looks server-qualified stays loose" do
      assert Composition.mcp_server("mcp__chrome__computer") == "chrome"
      assert Composition.mcp_server("mcp__nothing_after_the_server") == nil
      assert Composition.mcp_server("mcp____empty") == nil
      assert Composition.mcp_server("Bash") == nil
      # The tool half may carry its own separators; only the first two count.
      assert Composition.mcp_server("mcp__srv__a__b") == "srv"
    end

    defp child(name, tokens),
      do: %{name: name, tokens: tokens, exact_tokens: div(tokens, 10)}
  end
end
