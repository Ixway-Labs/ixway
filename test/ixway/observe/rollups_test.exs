defmodule Ixway.Observe.RollupsTest do
  @moduledoc """
  The rollup-backed window reads must be indistinguishable from the raw
  aggregates they replaced — same figures, same nil-is-not-zero semantics —
  for windows that start mid-hour, on the hour, and inside the current hour.
  The raw queries live here, in the test, so the implementation cannot drift
  in lockstep with its own expectations.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Budget, Key, Keys, Refusal}
  alias Ixway.Observe
  alias Ixway.Observe.{Coerce, Envelope, Ledger, RequestRecord, Rollups}
  alias Ixway.Pricing.Table

  @priced_model "rollup-priced-model"

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _count} =
      Table.put_rows([
        %{
          pattern: @priced_model,
          usage_type: "input",
          usd_per_million: Decimal.new(3),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: @priced_model,
          usage_type: "output",
          usd_per_million: Decimal.new(15),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    :ok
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
      session: %{
        id: "rollup-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"rollup","messages":[]}),
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end

  # A corpus spanning three hour buckets, two models, two backends, an error,
  # priced and unpriced rows, and a row with no usage at all.
  defp settle_corpus!(now) do
    two_hours = DateTime.add(now, -7200, :second)
    one_hour = DateTime.add(now, -4200, :second)

    settle!(
      requested_at: two_hours,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      backend_id: "backend-x",
      usage_override: %{"input_tokens" => 1000, "output_tokens" => 200}
    )

    settle!(
      requested_at: two_hours,
      requested_model: "rollup-free-model",
      resolved_model: "rollup-free-model",
      backend_id: "backend-y",
      usage_override: %{"input_tokens" => 50, "output_tokens" => 5, "cache_read_tokens" => 10}
    )

    settle!(
      requested_at: one_hour,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      backend_id: "backend-x",
      status: :upstream_error,
      http_status: 529,
      usage_override: %{"input_tokens" => 10, "output_tokens" => 0}
    )

    # No usage anywhere: token sums must stay nil for a window holding only
    # this row, not read as measured zeros.
    settle!(
      requested_at: DateTime.add(now, -30, :second),
      requested_model: "rollup-free-model",
      resolved_model: nil,
      backend_id: nil,
      status: :gateway_error,
      http_status: 529
    )

    Observe.sync()
  end

  ## Raw expectations — the queries the rollups replaced, verbatim

  defp raw_summary(from) do
    totals =
      Repo.one(
        from r in RequestRecord,
          where: r.requested_at >= ^from,
          select: %{
            requests: count(r.id),
            errors: filter(count(r.id), r.status != "ok"),
            unpriced: filter(count(r.id), r.unpriced),
            baseline_unpriced: filter(count(r.id), r.baseline_unpriced),
            interrupted: filter(count(r.id), r.interrupted),
            cost_usd: sum(r.cost_usd),
            saving_usd: sum(r.saving_usd),
            input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
            output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage)),
            cache_read_tokens: sum(fragment("(?->>'cache_read_tokens')::bigint", r.usage))
          }
      )

    Map.put(totals, :from, from)
  end

  defp raw_hourly_counts(from) do
    Repo.all(
      from r in RequestRecord,
        where: r.requested_at >= ^from,
        group_by: fragment("date_trunc('hour', ?)", r.requested_at),
        select: {fragment("date_trunc('hour', ?)", r.requested_at), count(r.id)}
    )
    |> Map.new(fn {at, count} ->
      {at |> to_utc() |> DateTime.truncate(:second), count}
    end)
  end

  defp raw_by_model(from) do
    Repo.all(
      from r in RequestRecord,
        where: r.requested_at >= ^from,
        group_by: [r.resolved_model, r.backend_id],
        select: %{
          model: r.resolved_model,
          backend_id: r.backend_id,
          requests: count(r.id),
          cost_usd: sum(r.cost_usd),
          unpriced: filter(count(r.id), r.unpriced),
          input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
          output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage))
        }
    )
  end

  defp to_utc(%DateTime{} = at), do: at
  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp assert_summary_equal(actual, expected) do
    assert actual.requests == expected.requests
    assert actual.errors == expected.errors
    assert actual.unpriced == expected.unpriced
    assert actual.baseline_unpriced == expected.baseline_unpriced
    assert actual.interrupted == expected.interrupted
    assert_decimal_equal(actual.cost_usd, expected.cost_usd)
    assert_decimal_equal(actual.saving_usd, expected.saving_usd)
    assert actual.input_tokens == expected.input_tokens
    assert actual.output_tokens == expected.output_tokens
    assert actual.cache_read_tokens == expected.cache_read_tokens
  end

  defp assert_decimal_equal(nil, nil), do: :ok

  defp assert_decimal_equal(%Decimal{} = actual, %Decimal{} = expected) do
    assert Decimal.compare(actual, expected) == :eq,
           "expected #{expected}, got #{actual}"
  end

  defp assert_decimal_equal(actual, expected) do
    flunk("nil/non-nil mismatch: got #{inspect(actual)}, expected #{inspect(expected)}")
  end

  defp by_key(groups) do
    Map.new(groups, fn group -> {{group.model, group.backend_id}, group} end)
  end

  test "summary matches the raw aggregate for mid-hour, on-hour, and edge-only windows" do
    now = DateTime.utc_now()
    settle_corpus!(now)

    for from <- [
          # Spans full interior buckets plus a partial edge.
          DateTime.add(now, -3 * 3600 - 613, :second),
          # Exactly on an hour boundary.
          now |> DateTime.add(-2 * 3600, :second) |> DateTime.truncate(:second),
          # Entirely inside the current (edge) hour.
          DateTime.add(now, -120, :second)
        ] do
      assert_summary_equal(Ledger.summary(from), raw_summary(from))
    end
  end

  test "a window with rows but no usage reports nil token sums, not zero" do
    now = DateTime.utc_now()
    settle_corpus!(now)

    # Only the no-usage gateway error falls in this window.
    from = DateTime.add(now, -60, :second)
    summary = Ledger.summary(from)

    assert summary.requests == 1
    assert summary.input_tokens == nil
    assert summary.cost_usd == nil
  end

  test "hourly matches the raw per-hour counts, zero-filled" do
    now = DateTime.utc_now()
    settle_corpus!(now)
    from = DateTime.add(now, -3 * 3600 - 613, :second)

    raw = raw_hourly_counts(from)
    hourly = Ledger.hourly(from)

    # Zero-filling: one entry per hour from the window start to now.
    assert length(hourly) >= 3

    for %{at: at, count: count} <- hourly do
      assert count == Map.get(raw, at, 0)
    end

    assert Enum.sum(Enum.map(hourly, & &1.count)) == Enum.sum(Map.values(raw))
  end

  test "by_model matches the raw grouping, including the nil-model group" do
    now = DateTime.utc_now()
    settle_corpus!(now)
    from = DateTime.add(now, -3 * 3600 - 613, :second)

    actual = by_key(Ledger.by_model(from))
    expected = by_key(raw_by_model(from))

    assert Map.keys(actual) |> Enum.sort() == Map.keys(expected) |> Enum.sort()

    for {key, expected_group} <- expected do
      group = Map.fetch!(actual, key)
      assert group.requests == expected_group.requests
      assert group.unpriced == expected_group.unpriced
      assert_decimal_equal(group.cost_usd, expected_group.cost_usd)
      assert group.input_tokens == expected_group.input_tokens
      assert group.output_tokens == expected_group.output_tokens
    end
  end

  test "watermark and expired_between match their raw equivalents" do
    now = DateTime.utc_now()
    settle_corpus!(now)
    from = DateTime.add(now, -3 * 3600 - 613, :second)

    raw_watermark =
      Repo.one(
        from r in RequestRecord, where: r.requested_at >= ^from, select: max(r.inserted_at)
      )

    assert Rollups.watermark(from) == raw_watermark

    # Cross-bucket and same-bucket expiry windows.
    pairs = [
      {DateTime.add(now, -3 * 3600, :second), DateTime.add(now, -1800, :second)},
      {DateTime.add(now, -50 * 60, :second), DateTime.add(now, -40 * 60, :second)}
    ]

    for {from, to} <- pairs do
      raw =
        Repo.aggregate(
          from(r in RequestRecord, where: r.requested_at >= ^from and r.requested_at < ^to),
          :count
        )

      assert Ledger.expired_between(from, to) == raw
    end
  end

  test "budget warm reads the spend rollup and self-heals a missing row" do
    {:ok, key, _token} =
      Keys.create_key(%{
        name: "rollup-budget-#{System.unique_integer([:positive])}",
        budget_usd: Decimal.new(100),
        budget_window: "daily"
      })

    now = DateTime.utc_now()

    settle!(
      requested_at: now,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      backend_id: "backend-x",
      key: key,
      usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 0}
    )

    Observe.sync()

    window = Budget.window_key("daily", now)
    window_key = Budget.window_key_string(window)

    # The writer's batch fold seeded the rollup: 1M input tokens at $3/M.
    assert {:ok, 3_000_000} = Rollups.budget_spent_micro(key.id, window_key)

    :ok = Budget.warm()
    assert Budget.spent_micro(key.id, window) == 3_000_000

    # Lose the rollup row: warm must fall back to the raw window SUM and
    # re-seed the row so the fallback runs once, not per sweep.
    Repo.delete_all(from(b in "budget_spend_rollups", where: b.window_key == ^window_key))
    assert Rollups.budget_spent_micro(key.id, window_key) == :missing

    :ok = Budget.warm()
    assert Budget.spent_micro(key.id, window) == 3_000_000
    assert {:ok, 3_000_000} = Rollups.budget_spent_micro(key.id, window_key)
  end

  describe "policy refusals" do
    # A budget refusal, a rate refusal and a backend failure, settled the way
    # the gateway records each, all in one hour with no model or backend so
    # they share a single bucket row.
    defp settle_refusals!(at) do
      key = %Key{name: "rollup-refused", rpm_limit: 1}

      budget =
        Refusal.budget_error(
          %{
            key: key,
            cause: :reached,
            window: "daily",
            limit_micro: 1_000_000,
            spent_micro: 1_000_000,
            estimate_micro: 0,
            resets_at: ~U[2026-09-27 00:00:00Z]
          },
          "budget reached"
        )

      settle!(
        requested_at: at,
        requested_model: "rollup-refused-model",
        status: :gateway_error,
        http_status: 429,
        error: budget
      )

      settle!(
        requested_at: at,
        requested_model: "rollup-refused-model",
        status: :gateway_error,
        http_status: 429,
        error: Refusal.rate_error(key, :rpm, "rpm used")
      )

      settle!(
        requested_at: at,
        requested_model: "rollup-refused-model",
        status: :upstream_error,
        http_status: 502,
        error: %{"type" => "api_error", "message" => "backend failed"}
      )

      Observe.sync()
    end

    defp bucket_counts(at) do
      bucket = at |> DateTime.truncate(:second) |> Coerce.beginning_of_hour()

      Repo.one(
        from l in "ledger_rollups",
          where: l.bucket_start == ^bucket and l.resolved_model == "" and l.backend_id == "",
          select: {l.errors, l.refused}
      )
    end

    test "count in errors and, separately, in refused — in the bucket and the window" do
      now = DateTime.utc_now()
      at = DateTime.add(now, -2 * 3600, :second)
      settle_refusals!(at)

      assert bucket_counts(at) == {3, 2}

      summary = Ledger.summary(DateTime.add(now, -3 * 3600, :second))
      assert summary.errors == 3
      assert summary.refused == 2
    end

    test "the partial edge hour counts them the way the buckets do" do
      hour =
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> Coerce.beginning_of_hour()

      settle_refusals!(hour)

      # A window opening on the hour reads that hour from raw rows.
      summary = Rollups.summary(hour)
      assert summary.errors == 3
      assert summary.refused == 2
    end

    test "a rebuild restores the count, and the audit notices it missing" do
      now = DateTime.utc_now()
      at = DateTime.add(now, -2 * 3600, :second)
      since = DateTime.add(now, -3 * 3600, :second)
      settle_refusals!(at)

      assert Rollups.conservation_findings(since) == []

      # A bucket written before the counter existed reads zero refusals.
      Repo.update_all(from(l in "ledger_rollups"), set: [refused: 0])
      assert Ledger.summary(since).refused == 0

      assert [finding] = Rollups.conservation_findings(since)
      assert finding =~ "0 policy refusal(s); the raw ledger holds 2"

      :ok = Rollups.rebuild()
      assert bucket_counts(at) == {3, 2}
      assert Rollups.conservation_findings(since) == []
    end
  end

  test "rebuild re-derives the buckets from raw rows" do
    now = DateTime.utc_now()
    settle_corpus!(now)
    from = DateTime.add(now, -3 * 3600 - 613, :second)

    expected = raw_summary(from)

    # Simulate drift: lose every bucket, figures go wrong, rebuild restores.
    Repo.delete_all(from(l in "ledger_rollups"))
    refute Ledger.summary(from).requests == expected.requests

    :ok = Rollups.rebuild()
    assert_summary_equal(Ledger.summary(from), expected)
  end

  describe "speed counters" do
    # Each request settles through the ordinary writer, then the buckets are
    # rebuilt from raw rows by `Ixway.Latency.Sample.rollup_columns_sql/0`:
    # both spellings of the rule must give the same counters.
    test "the writer's fold and the rebuild agree" do
      now = DateTime.utc_now()
      dispatch = DateTime.add(now, -30, :second)

      speed! = fn stream, first_ms, gen_ms, usage, extra ->
        first = DateTime.add(dispatch, first_ms, :millisecond)

        settle!(
          [
            requested_at: DateTime.add(dispatch, -20, :millisecond),
            upstream_started_at: dispatch,
            first_byte_at: first,
            completed_at: DateTime.add(first, gen_ms, :millisecond),
            stream: stream,
            requested_model: "speed-model",
            resolved_model: "speed-model",
            backend_id: "speed-backend",
            usage_override: usage,
            # A real turn: without tools or a token cap the request
            # classifies as a probe, which never describes provider speed.
            request_body:
              ~s({"model":"speed-model","max_tokens":4096,"messages":[{"role":"user","content":"Hi"}]})
          ] ++ extra
        )
      end

      speed!.(true, 300, 2000, %{"input_tokens" => 10, "output_tokens" => 400}, [])
      speed!.(true, 500, 1000, %{"input_tokens" => 10, "output_tokens" => 100}, [])
      speed!.(true, 200, 1000, %{"input_tokens" => 10}, [])
      speed!.(false, 900, 100, %{"input_tokens" => 10, "output_tokens" => 50}, [])
      speed!.(true, 100, 100, %{"input_tokens" => 10, "output_tokens" => 9}, interrupted: true)
      speed!.(true, 100, 100, %{"input_tokens" => 10, "output_tokens" => 9}, http_status: 500)
      Observe.sync()

      written = speed_counters()
      assert written.stream_speed_rows == 3
      assert written.throughput_rows == 2
      assert written.throughput_tokens == 500
      assert_in_delta written.throughput_seconds, 3.0, 0.001
      assert_in_delta written.stream_first_byte_ms, 1000.0, 0.01
      assert written.unary_speed_rows == 1
      assert_in_delta written.unary_duration_ms, 1000.0, 0.01

      :ok = Rollups.rebuild()
      rebuilt = speed_counters()

      for {column, value} <- written do
        assert_in_delta value, rebuilt[column], 0.01, "#{column} differs after rebuild"
      end
    end
  end

  defp speed_counters do
    Repo.one(
      from l in "ledger_rollups",
        where: l.backend_id == "speed-backend" and l.resolved_model == "speed-model",
        select: %{
          stream_speed_rows: type(sum(l.stream_speed_rows), :integer),
          stream_first_byte_ms: type(sum(l.stream_first_byte_ms), :float),
          throughput_rows: type(sum(l.throughput_rows), :integer),
          throughput_tokens: type(sum(l.throughput_tokens), :integer),
          throughput_seconds: type(sum(l.throughput_seconds), :float),
          unary_speed_rows: type(sum(l.unary_speed_rows), :integer),
          unary_duration_ms: type(sum(l.unary_duration_ms), :float)
        }
    )
  end
end
