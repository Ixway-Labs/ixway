defmodule Ixway.Observe.InputTokensTest do
  @moduledoc """
  Input in the hour rollups means what it means on a request row:
  `Ixway.Pricing.total_input/1` — uncached input plus cache reads plus
  cache writes — summed per request with the provider-style discriminator,
  never the provider's raw `input_tokens` meter. A request with no usage
  adds nothing, and an hour folded before the columns existed makes every
  window that includes it unknown until a rebuild, never a partial total.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Coerce, Envelope, InputTokens, Ledger, Overview, Rollups, Spend}
  alias Ixway.Pricing

  @model "input-tokens-model"

  # Anthropic-style: the raw meter is only the uncached remainder, so a sum of
  # it says 12 where the model read 52,512.
  @anthropic %{
    "input_tokens" => 12,
    "output_tokens" => 40,
    "cache_read_tokens" => 50_000,
    "cache_write_5m_tokens" => 2_000,
    "cache_write_1h_tokens" => 500,
    "input_includes_cached" => false
  }

  # OpenAI-style: the raw meter already includes the 700 read from cache.
  @inclusive %{
    "input_tokens" => 1_000,
    "output_tokens" => 9,
    "cache_read_tokens" => 700,
    "input_includes_cached" => true
  }

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp settle!(at, usage) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{
        id: "input-tokens-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"input-tokens","messages":[]}),
      egress_path: :passthrough,
      requested_model: @model,
      resolved_model: @model,
      backend_id: "input-tokens-backend",
      usage_override: usage
    })
  end

  defp settle_three!(at) do
    for usage <- [@anthropic, @inclusive, nil], do: settle!(at, usage)
    Observe.sync()
  end

  defp bucket(at) do
    start = at |> DateTime.truncate(:second) |> Coerce.beginning_of_hour()

    Repo.one(
      from l in "ledger_rollups",
        where: l.bucket_start == ^start and l.resolved_model == ^@model,
        select: %{
          requests: l.requests,
          input_tokens: l.input_tokens,
          total_input_tokens: l.total_input_tokens,
          uncached_input_tokens: l.uncached_input_tokens,
          cache_write_tokens: l.cache_write_tokens
        }
    )
  end

  defp expected_total, do: Pricing.total_input(@anthropic) + Pricing.total_input(@inclusive)

  describe "the writer's fold" do
    test "adds Input per request with the discriminator, and nothing for no usage" do
      at = DateTime.add(DateTime.utc_now(), -2 * 3600, :second)
      settle_three!(at)

      assert %{
               requests: 3,
               # The raw meter, kept for compatibility: 12 + 1,000.
               input_tokens: 1_012,
               # 12 + 50,000 + 2,500, and max(1,000, 700).
               total_input_tokens: 53_512,
               # 12, and 1,000 − 700.
               uncached_input_tokens: 312,
               cache_write_tokens: 2_500
             } = bucket(at)

      assert expected_total() == 53_512
    end

    test "the window summary equals Pricing.total_input/1 summed over its requests" do
      now = DateTime.utc_now()
      settle_three!(DateTime.add(now, -2 * 3600, :second))
      # And the same three again in the current, raw-read edge hour.
      edge = now |> DateTime.truncate(:second) |> Coerce.beginning_of_hour()
      settle_three!(edge)

      for from <- [DateTime.add(now, -3 * 3600 - 613, :second), edge] do
        summary = Ledger.summary(from)
        times = if from == edge, do: 1, else: 2

        assert summary.total_input_tokens == Decimal.new(expected_total() * times)
        assert summary.uncached_input_tokens == Decimal.new(312 * times)
        assert summary.cache_write_tokens == Decimal.new(2_500 * times)
        assert summary.input_unknown_rows == 0
        # Cache reads are part of Input, so their share can never pass 100%.
        assert Decimal.compare(summary.cache_read_tokens, summary.total_input_tokens) == :lt
      end

      [model] = Rollups.by_model(DateTime.add(now, -3 * 3600 - 613, :second))
      assert model.total_input_tokens == Decimal.new(expected_total() * 2)

      [slice] =
        :model
        |> Spend.by_dimension(DateTime.add(now, -3 * 3600 - 613, :second))
        |> Enum.filter(&(&1.value == @model))

      assert slice.total_input_tokens == Decimal.new(expected_total() * 2)
      assert slice.uncached_input_tokens == Decimal.new(312 * 2)
      assert slice.cache_write_tokens == Decimal.new(2_500 * 2)
    end

    test "a window with requests but no usage reads unknown, not zero" do
      now = DateTime.utc_now()
      settle!(DateTime.add(now, -2 * 3600, :second), nil)
      Observe.sync()

      summary = Ledger.summary(DateTime.add(now, -3 * 3600, :second))
      assert summary.requests == 1
      assert summary.total_input_tokens == nil
      assert summary.uncached_input_tokens == nil
      assert summary.cache_write_tokens == nil
      assert summary.input_unknown_rows == 0
    end
  end

  describe "an hour folded before the columns existed" do
    setup do
      now = DateTime.utc_now()
      old = DateTime.add(now, -3 * 3600, :second)
      recent = DateTime.add(now, -2 * 3600, :second)
      settle_three!(old)
      settle_three!(recent)

      # What a bucket written by the previous release holds after the migration.
      old_start = old |> DateTime.truncate(:second) |> Coerce.beginning_of_hour()

      for table <- ~w(ledger_rollups spend_rollups) do
        Repo.update_all(from(l in table, where: l.bucket_start == ^old_start),
          set: [total_input_tokens: nil, uncached_input_tokens: nil, cache_write_tokens: nil]
        )
      end

      %{now: now, old: old, recent: recent, since: DateTime.add(now, -4 * 3600, :second)}
    end

    test "makes every window that includes it unknown, never a partial total", ctx do
      summary = Ledger.summary(ctx.since)
      assert summary.total_input_tokens == nil
      assert summary.uncached_input_tokens == nil
      assert summary.cache_write_tokens == nil
      # The two usage-reporting requests in the old hour.
      assert summary.input_unknown_rows == 2
      # The raw meter is untouched.
      assert summary.input_tokens == Decimal.new(2 * 1_012)

      assert [%{total_input_tokens: nil, input_unknown_rows: 2}] = Rollups.by_model(ctx.since)

      for dimension <- Spend.dimensions() do
        assert Enum.all?(Spend.by_dimension(dimension, ctx.since), &is_nil(&1.total_input_tokens))
      end

      # The per-hour reads say which hour is unknown.
      buckets = Spend.buckets(:model, ctx.since)
      assert Enum.any?(buckets, &(is_nil(&1.total_input_tokens) and &1.input_unknown_rows == 2))

      # A window after it is unaffected.
      later = Ledger.summary(DateTime.add(ctx.recent, -60, :second))
      assert later.total_input_tokens == Decimal.new(expected_total())
    end

    test "stays unknown when the new release adds to the hour", ctx do
      settle!(ctx.old, @inclusive)
      Observe.sync()

      assert %{total_input_tokens: nil, requests: 4} = bucket(ctx.old)
      assert Ledger.summary(ctx.since).total_input_tokens == nil
    end

    test "is reported by both conservation audits and refilled by a rebuild", ctx do
      assert [finding] = Rollups.conservation_findings(ctx.since)
      assert finding =~ "2 usage-reporting request(s) in hours folded before Input was recorded"

      assert Spend.conservation_findings(ctx.since)
             |> Enum.count(&(&1 =~ "folded before Input was recorded")) ==
               length(Spend.dimensions())

      :ok = Rollups.rebuild()
      :ok = Spend.rebuild()

      assert %{total_input_tokens: 53_512, uncached_input_tokens: 312, cache_write_tokens: 2_500} =
               bucket(ctx.old)

      summary = Ledger.summary(ctx.since)
      assert summary.total_input_tokens == Decimal.new(expected_total() * 2)
      assert summary.input_unknown_rows == 0
      assert Rollups.conservation_findings(ctx.since) == []
      assert Spend.conservation_findings(ctx.since) == []
    end
  end

  test "a short bucket (an increment upserted without the columns) is an audit finding" do
    now = DateTime.utc_now()
    at = DateTime.add(now, -2 * 3600, :second)
    settle_three!(at)

    Repo.update_all(from(l in "ledger_rollups", where: l.resolved_model == ^@model),
      set: [total_input_tokens: 12]
    )

    assert [finding] = Rollups.conservation_findings(DateTime.add(now, -3 * 3600, :second))
    assert finding =~ "report Input 12"
    assert finding =~ "raw ledger sums to 53512"
  end

  describe "the overview's live fold" do
    test "folds Input from the tail broadcast, as the reconcile reads it" do
      :ok = Overview.reconcile()
      settle_three!(DateTime.utc_now())
      Overview.flush()

      folded = Overview.snapshot(:day).summary
      assert folded.total_input_tokens == expected_total()
      assert folded.uncached_input_tokens == 312
      assert folded.cache_write_tokens == 2_500

      :ok = Overview.reconcile()
      read = Overview.snapshot(:day).summary
      assert read.total_input_tokens == Decimal.new(expected_total())
    end

    test "an unknown window stays unknown as requests arrive" do
      acc = InputTokens.unknown(3)
      row = %{total_input_tokens: 10, uncached_input_tokens: 10, cache_write_tokens: nil}
      assert %{total_input_tokens: nil, input_unknown_rows: 3} = InputTokens.add_row(acc, row)
    end

    test "a broadcast with the raw meter but no Input makes the total unknown" do
      acc = %{total_input_tokens: 100, uncached_input_tokens: 40, cache_write_tokens: 0}

      assert %{total_input_tokens: nil, input_unknown_rows: 1} =
               InputTokens.add_row(acc, %{input_tokens: 5})

      # No usage at all adds nothing.
      assert %{total_input_tokens: 100} = InputTokens.add_row(acc, %{input_tokens: nil})
    end
  end

  test "cache_writes/1 sums the write tiers present and is nil without one" do
    assert InputTokens.cache_writes(@anthropic) == 2_500
    assert InputTokens.cache_writes(@inclusive) == nil
    assert InputTokens.cache_writes(%{"cache_write_tokens" => 7}) == 7
    assert InputTokens.cache_writes(nil) == nil
  end
end
