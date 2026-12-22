defmodule Ixway.Observe.WasteTest do
  @moduledoc """
  The priced waste report partitions replay
  cost without double-counting.

  "Without double-counting" is the whole assertion, and it is structural
  rather than careful — every figure is a named part of an identity that
  already held before this module existed. So these tests check the identities,
  not the individual numbers: billed input splits into attributable and replay,
  replay splits into cache-served and replay above the cache-read rate, and the two subset
  figures (unused tool definitions, interrupted output) come out of sets that
  cannot overlap replay.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Derive, Envelope, RequestRecord, Waste}
  alias Ixway.Pricing.Table

  @model "waste-test-model"

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _count} =
      Table.put_rows([
        price("input", "3.00"),
        price("output", "15.00"),
        price("cache_read", "0.30"),
        price("cache_write_1h", "6.00")
      ])

    :ok
  end

  defp price(usage_type, per_million) do
    %{
      pattern: @model,
      usage_type: usage_type,
      usd_per_million: Decimal.new(per_million),
      effective_from: ~U[2026-01-01 00:00:00Z],
      provenance: "catalog"
    }
  end

  defp settle!(attrs) do
    base = %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: @model,
      resolved_model: @model,
      backend_id: "waste-backend",
      session: %{
        id: "waste-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end

  # Two requests in one conversation: the second re-sends the first's whole
  # prompt, which is the replay this module exists to price.
  defp settle_conversation! do
    first = ~s({"model":"#{@model}","messages":[{"role":"user","content":"alpha beta gamma"}]})

    second =
      ~s({"model":"#{@model}","messages":[{"role":"user","content":"alpha beta gamma"},) <>
        ~s({"role":"assistant","content":"reply"},{"role":"user","content":"delta"}]})

    settle!(
      request_body: first,
      usage_override: %{"input_tokens" => 1000, "output_tokens" => 100}
    )

    Observe.sync()
    run_derivation!()

    settle!(
      request_body: second,
      usage_override: %{
        "input_tokens" => 200,
        "output_tokens" => 50,
        "cache_read_tokens" => 900,
        "cache_write_1h_tokens" => 100
      }
    )

    Observe.sync()
    run_derivation!()
  end

  # `config/test.exs` sets Oban to :manual, so derivation has to be driven.
  defp run_derivation! do
    Oban.Testing.with_testing_mode(:inline, fn ->
      Repo.all(
        from r in RequestRecord, where: is_nil(r.derived_at), select: type(r.id, Ecto.UUID)
      )
      |> Enum.each(&Derive.enqueue/1)
    end)
  end

  # A client that hung up mid-stream: the prompt count is final, the output
  # total never arrived, and `usage_complete` says so (ADR-0109).
  defp settle_cancelled! do
    settle!(
      request_body: ~s({"model":"#{@model}","messages":[{"role":"user","content":"alpha beta"}]}),
      status: :client_cancelled,
      interrupted: true,
      usage_override: %{
        "input_tokens" => 1000,
        "output_tokens" => nil,
        "usage_complete" => false
      }
    )

    Observe.sync()
    run_derivation!()
  end

  # The hourly tokenizer, stood in for: `config/test.exs` runs Oban manually,
  # so no block is ever counted unless a test counts it.
  defp count_blocks!(per_block) do
    Repo.update_all(from(c in "content_blocks"),
      set: [token_len: per_block, tokenizer: "waste-test-tokenizer"]
    )
  end

  defp window, do: {DateTime.add(DateTime.utc_now(), -3600, :second), DateTime.utc_now()}

  defp report do
    {from, to} = window()
    Waste.report(from, to)
  end

  defp rows, do: Repo.all(from r in RequestRecord, order_by: r.requested_at)

  defp assert_decimal(actual, expected) do
    assert %Decimal{} = actual, "expected a Decimal, got #{inspect(actual)}"

    assert Decimal.compare(actual, Decimal.new(expected)) == :eq,
           "expected #{expected}, got #{actual}"
  end

  describe "the partition" do
    test "billed input splits into attributable and replay, and nothing else" do
      settle_conversation!()
      report = report()

      assert report.billed_input_tokens > 0
      assert report.replay_tokens > 0
      assert report.attributable_tokens + report.replay_tokens == report.billed_input_tokens
    end

    test "replay cost is exactly its cache-served and overpay halves" do
      settle_conversation!()
      report = report()

      assert_decimal(
        report.replay_cost_usd,
        Decimal.to_string(
          Decimal.add(report.replay_cached_usd, report.replay_overpay_usd),
          :normal
        )
      )
    end

    test "cache-served replay is charged at cache-read rates, overpay at write rates" do
      settle_conversation!()
      [_first, second] = rows()

      # The second request replays 1,000 tokens of the first: 900 came back
      # from the cache at $0.30/M, and the 100 the cache no longer held were
      # re-written at $6.00/M. Pricing all 1,000 at either rate would be out
      # by an order of magnitude in one direction or the other.
      assert second.replay_tokens == 1000
      assert_decimal(second.replay_cached_usd, "0.00027")
      assert_decimal(second.replay_overpay_usd, "0.0006")
    end

    test "a request with nothing replayed prices no replay, rather than zero" do
      settle_conversation!()
      [first, _second] = rows()

      assert first.replay_tokens == 0
      assert first.replay_cached_usd == nil
      assert first.replay_overpay_usd == nil
    end

    test "replay uses every billed band and a missing band cost stays unknown" do
      settle_conversation!()
      [_first, second] = rows()
      read = Enum.find(second.cost_line_items, &(&1["usage_type"] == "cache_read"))
      other = List.delete(second.cost_line_items, read)

      lines = [
        Map.merge(read, %{"tokens" => 600, "usd" => "0.00012"}),
        Map.merge(read, %{"tokens" => 300, "usd" => "0.00015"}) | other
      ]

      fields = Waste.fields(%{second | cost_line_items: lines})
      assert_decimal(fields[:replay_cached_usd], "0.00027")
      assert_decimal(fields[:replay_overpay_usd], "0.0006")
      refute fields[:waste_unpriced]

      [band | rest] = lines
      incomplete = Waste.fields(%{second | cost_line_items: [Map.delete(band, "usd") | rest]})
      assert incomplete[:replay_cached_usd] == nil
      assert incomplete[:waste_unpriced]
    end
  end

  describe "interrupted output" do
    test "is counted as waste and stays out of the input partition" do
      settle!(
        request_body: ~s({"model":"#{@model}","messages":[{"role":"user","content":"x"}]}),
        interrupted: true,
        usage_override: %{"input_tokens" => 100, "output_tokens" => 400}
      )

      Observe.sync()
      run_derivation!()

      report = report()

      assert report.interrupted_requests == 1
      assert report.interrupted_output_tokens == 400
      # 400 output tokens at $15/M.
      assert_decimal(report.interrupted_output_usd, "0.006")
      # Output waste must not disturb the input identity.
      assert report.attributable_tokens + report.replay_tokens == report.billed_input_tokens
    end

    test "a completed request wastes no output" do
      settle!(
        request_body: ~s({"model":"#{@model}","messages":[{"role":"user","content":"x"}]}),
        usage_override: %{"input_tokens" => 100, "output_tokens" => 400}
      )

      Observe.sync()
      run_derivation!()

      assert report().interrupted_output_tokens == 0
      assert report().interrupted_output_unknown == 0
      [row] = rows()
      assert row.interrupted_output_tokens == 0
    end

    test "an output count that never arrived is unknown, never a measured zero" do
      settle_cancelled!()

      [row] = rows()

      # The unpriced-is-not-zero rule: the client cancelled before the terminal
      # usage frame, so how much output was generated and thrown away is not
      # known. Recording 0 here says the interruption wasted nothing.
      assert row.interrupted_output_tokens == nil
      assert row.interrupted_output_usd == nil
      assert row.waste_unpriced

      report = report()
      assert report.interrupted_requests == 1
      assert report.interrupted_output_unknown == 1
      assert report.unpriced == 1
    end

    test "an interrupted request still prices the prompt the provider billed" do
      settle_cancelled!()

      [row] = rows()

      # The input side of a cancelled stream is final and was charged for.
      # Before ADR-0115 the whole costing was dropped, so these tokens left
      # the waste partition entirely and read as $0 of replay.
      assert row.unpriced
      assert row.cost_usd == nil
      assert row.total_input_tokens == 1000
      assert Enum.any?(row.cost_line_items, &(&1["usage_type"] == "input"))
    end
  end

  describe "discarded tokens" do
    test "counts the prompt an interrupted request paid for and threw away" do
      settle_cancelled!()
      count_blocks!(40)

      discarded = Waste.discarded(Waste.absolute(elem(window(), 0), elem(window(), 1)))

      assert discarded.requests == 1
      assert discarded.prompt_tokens > 0
      assert discarded.prompt_uncounted == 0
      assert discarded.output_unknown == 1
    end

    test "names the requests whose prompt is only partly counted" do
      settle_cancelled!()

      # Nothing has been through the local tokenizer yet, which is the state
      # every freshly interrupted request is in (ADR-0078: a request with no
      # attribution rows is never re-derived by the counting pass).
      discarded = Waste.discarded(Waste.absolute(elem(window(), 0), elem(window(), 1)))

      assert discarded.prompt_tokens == 0
      assert discarded.prompt_uncounted == 1
    end

    test "a completed request discards nothing" do
      settle!(
        request_body: ~s({"model":"#{@model}","messages":[{"role":"user","content":"x"}]}),
        usage_override: %{"input_tokens" => 100, "output_tokens" => 400}
      )

      Observe.sync()
      run_derivation!()
      count_blocks!(40)

      discarded = Waste.discarded(Waste.absolute(elem(window(), 0), elem(window(), 1)))

      assert discarded.requests == 0
      assert discarded.prompt_tokens == 0
    end
  end

  describe "unpriced waste" do
    test "tokens wasted with no recorded rates are named, never valued at zero" do
      settle_conversation!()

      # Strip the price provenance the way every row settled before it was
      # recorded has it: the tokens are still known.
      Repo.update_all(from(r in RequestRecord), set: [cost_line_items: nil])
      rederive!()

      report = report()

      assert report.unpriced > 0
      assert report.replay_tokens > 0
      assert report.replay_cost_usd == nil
    end
  end

  describe "the pricing policy (ADR-0300)" do
    test "a request at $0.00 by policy wastes $0.00, even with no rate lines" do
      settle_conversation!()

      # A subscription priced at $0.00 by policy records no rate lines at all:
      # its waste is a recorded $0.00, not money nobody knows.
      Repo.update_all(from(r in RequestRecord),
        set: [
          cost_line_items: nil,
          cost_usd: Decimal.new(0),
          unpriced: false,
          cost_basis: "policy_zero",
          cost_provenance: "policy_zero"
        ]
      )

      rederive!()
      report = report()

      assert report.unpriced == 0
      assert report.replay_tokens > 0
      assert_decimal(report.replay_cost_usd, "0")
      assert_decimal(report.total_usd, "0")
      assert report.policy_zero_requests == 2
      assert report.estimated_usd == nil
    end

    test "the local default before the policy counts as $0.00 by policy" do
      settle_conversation!()

      Repo.update_all(from(r in RequestRecord),
        set: [cost_usd: Decimal.new(0), unpriced: false, cost_provenance: "local_default"]
      )

      assert report().policy_zero_requests == 2
    end

    test "waste on an estimated request is counted apart as an estimate" do
      settle_conversation!()
      [_first, second] = rows()

      Repo.update_all(from(r in RequestRecord, where: r.id == ^second.id),
        set: [cost_basis: "estimated_api_equivalent", cost_provenance: "estimated_api_equivalent"]
      )

      report = report()

      # The second request is the only one that replayed anything, so the
      # whole known waste is its estimate.
      assert_decimal(report.estimated_usd, Decimal.to_string(report.total_usd, :normal))
      assert report.estimated_requests == 1
      assert report.policy_zero_requests == 0
    end

    test "an unpriced request stays unpriced whatever the policy" do
      settle_conversation!()

      Repo.update_all(from(r in RequestRecord),
        set: [cost_line_items: nil, cost_usd: nil, unpriced: true, cost_basis: nil]
      )

      rederive!()
      report = report()

      assert report.unpriced > 0
      assert report.replay_cost_usd == nil
      assert report.policy_zero_requests == 0
    end
  end

  describe "the audit invariant" do
    test "is silent on a sound partition and loud when the stored figure drifts" do
      settle_conversation!()
      since = DateTime.add(DateTime.utc_now(), -3600, :second)

      assert Waste.partition_findings(since) == []

      Repo.update_all(
        from(r in RequestRecord, where: r.replay_tokens > 0),
        set: [replay_tokens: 999_999]
      )

      findings = Waste.partition_findings(since)
      assert findings != []
      assert Enum.any?(findings, &(&1 =~ "replay tokens"))
    end

    test "flags tool-definition tokens that exceed what was attributed" do
      settle_conversation!()
      since = DateTime.add(DateTime.utc_now(), -3600, :second)

      Repo.update_all(from(r in RequestRecord), set: [unused_tool_def_tokens: 999_999])

      assert Enum.any?(
               Waste.partition_findings(since),
               &(&1 =~ "more unused tool-definition tokens")
             )
    end
  end

  # Re-derivation after a mutation, so the waste columns are recomputed from
  # what is on disk now.
  defp rederive! do
    Repo.update_all(from(r in RequestRecord), set: [derived_at: nil])
    run_derivation!()
  end
end
