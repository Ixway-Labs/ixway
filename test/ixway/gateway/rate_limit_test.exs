defmodule Ixway.Gateway.RateLimitTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Key, Keys, RateLimit}

  test "the default clock uses the same UTC-minute counter as an explicit instant" do
    key = %Key{id: Ecto.UUID.generate(), rpm_limit: 1}
    before_window = RateLimit.window_key(DateTime.utc_now())

    assert :ok = RateLimit.check_and_admit(key)

    after_window = RateLimit.window_key(DateTime.utc_now())
    id = key.id

    assert [{{{:gateway_rate, :rpm, ^id}, window}, 1, _expires}] =
             :ets.match_object(RateLimit.table(), {{{:gateway_rate, :rpm, id}, :_}, :_, :_})

    assert window in before_window..after_window

    instant = DateTime.from_unix!(window * 60 + 30)
    assert {:error, {:rate_limited, ^key, :rpm, 30}} = RateLimit.check_and_admit(key, instant)
  end

  test "RPM admission is atomic under concurrent depletion" do
    key = %Key{id: Ecto.UUID.generate(), rpm_limit: 10}
    now = ~U[2026-08-20 12:34:30Z]

    results =
      1..40
      |> Task.async_stream(fn _ -> RateLimit.check_and_admit(key, now) end,
        max_concurrency: 40,
        ordered: false
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &(&1 == :ok)) == 10
    assert Enum.count(results, &match?({:error, {:rate_limited, _, :rpm, _}}, &1)) == 30
    assert RateLimit.counters(key.id, RateLimit.window_key(now)).rpm == 10
  end

  test "the next UTC minute is a fresh window" do
    key = %Key{id: Ecto.UUID.generate(), rpm_limit: 1}

    assert :ok = RateLimit.check_and_admit(key, ~U[2026-08-20 12:34:59Z])

    assert {:error, {:rate_limited, ^key, :rpm, 1}} =
             RateLimit.check_and_admit(key, ~U[2026-08-20 12:34:59Z])

    assert :ok = RateLimit.check_and_admit(key, ~U[2026-08-20 12:35:00Z])
  end

  test "TPM refuses at the settled limit and reopens next minute" do
    key = %Key{id: Ecto.UUID.generate(), tpm_limit: 100}
    now = ~U[2026-08-20 12:34:30Z]
    window = RateLimit.window_key(now)

    RateLimit.record_tokens(key.id, window, 70)

    assert :ok = RateLimit.check_and_admit(key, now)

    assert :ok = RateLimit.record_usage(key, %{"input_tokens" => 20, "output_tokens" => 10}, now)

    assert {:error, {:rate_limited, ^key, :tpm, 30}} =
             RateLimit.check_and_admit(key, now)

    assert :ok = RateLimit.check_and_admit(key, DateTime.add(now, 30, :second))
  end

  test "a TPM refusal does not consume an RPM admission" do
    key = %Key{id: Ecto.UUID.generate(), rpm_limit: 1, tpm_limit: 10}
    now = ~U[2026-08-20 12:34:30Z]

    RateLimit.record_tokens(key.id, RateLimit.window_key(now), 11)
    assert {:error, {:rate_limited, ^key, :tpm, _}} = RateLimit.check_and_admit(key, now)
    assert RateLimit.counters(key.id, RateLimit.window_key(now)).rpm == 0
  end

  test "TPM counts uncached input, cache writes and output with either input convention" do
    now = ~U[2026-08-20 12:34:30Z]

    for {input, includes_cached} <- [{400, false}, {150_800, true}] do
      key = %Key{id: Ecto.UUID.generate(), tpm_limit: 1_000}

      usage = %{
        "input_tokens" => input,
        "input_includes_cached" => includes_cached,
        "cache_read_tokens" => 150_000,
        "cache_write_tokens" => 100,
        "cache_write_5m_tokens" => 100,
        "cache_write_1h_tokens" => 200,
        "output_tokens" => 100,
        "reasoning_tokens" => 50
      }

      assert :ok = RateLimit.record_usage(key, usage, now)
      assert RateLimit.counters(key.id, RateLimit.window_key(now)).tpm == 900
    end
  end

  test "a cold request may exceed TPM but subsequent work waits for the next minute" do
    key = %Key{id: Ecto.UUID.generate(), tpm_limit: 100_000}
    now = ~U[2026-08-20 12:34:30Z]

    assert :ok = RateLimit.check_and_admit(key, now)
    assert :ok = RateLimit.record_usage(key, %{"input_tokens" => 200_000}, now)

    assert {:error, {:rate_limited, ^key, :tpm, 30}} = RateLimit.check_and_admit(key, now)
    assert :ok = RateLimit.check_and_admit(key, DateTime.add(now, 30, :second))
  end

  test "known cache writes and output still count with incomplete input usage" do
    key = %Key{id: Ecto.UUID.generate(), tpm_limit: 100}
    now = ~U[2026-08-20 12:34:30Z]

    usage = %{
      "usage_complete" => false,
      "input_tokens" => nil,
      "cache_read_tokens" => 150_000,
      "cache_write_5m_tokens" => 100,
      "output_tokens" => 20
    }

    assert :ok = RateLimit.record_usage(key, usage, now)
    assert RateLimit.counters(key.id, RateLimit.window_key(now)).tpm == 120
    assert {:error, {:rate_limited, ^key, :tpm, 30}} = RateLimit.check_and_admit(key, now)
  end

  describe "warm/0" do
    test "reconciliation preserves nonexpired counters for surface-scoped keys" do
      {:ok, base, _token} =
        Keys.create_key(%{name: "rl-scoped-#{System.unique_integer([:positive])}"})

      # A newer minute can already be accepting when reconciliation crosses
      # the boundary. A future fixture keeps that race independent of wall time.
      now = DateTime.add(DateTime.utc_now(), 60, :second)

      keys =
        for id <- [
              base.id <> ":economics",
              base.id <> ":batches",
              base.id <> ":feedback",
              "system-one-api:#{base.id}"
            ] do
          %{base | id: id, rpm_limit: 1, tpm_limit: nil}
        end

      for key <- keys, do: assert(:ok = RateLimit.check_and_admit(key, now))
      expired_window = RateLimit.window_key(now) - 2
      RateLimit.apply_delta(:rpm, "expired-scoped-key", expired_window, 1)
      assert :ok = RateLimit.warm()
      # Hammer owns expiry independently of the authority refresh schedule.
      owner = :ets.info(RateLimit.table(), :owner)
      send(owner, :clean)
      :sys.get_state(owner)
      assert RateLimit.counters("expired-scoped-key", expired_window).rpm == 0

      for key <- keys do
        assert {:error, {:rate_limited, ^key, :rpm, _}} = RateLimit.check_and_admit(key, now)
      end
    end

    test "rebuilds the same cache-aware count without reopening settled capacity" do
      {:ok, key, _token} =
        Keys.create_key(%{
          name: "rl-warm-#{System.unique_integer([:positive])}",
          tpm_limit: 1_000
        })

      now = DateTime.utc_now()

      usage = %{
        "input_tokens" => 150_500,
        "input_includes_cached" => true,
        "cache_read_tokens" => 150_000,
        "cache_write_5m_tokens" => 100,
        "output_tokens" => 100
      }

      Repo.insert!(%Ixway.Observe.RequestRecord{
        virtual_key_id: key.id,
        status: "ok",
        requested_at: now,
        usage: usage,
        idempotency_key: :crypto.strong_rand_bytes(32),
        chain_id: "test-rate-#{key.id}",
        chain_seq: 1,
        row_hash: :crypto.strong_rand_bytes(32),
        inserted_at: now
      })

      assert :ok = RateLimit.warm()
      window = RateLimit.window_key(now)
      assert RateLimit.counters(key.id, window) == %{rpm: 1, tpm: 600}

      RateLimit.record_tokens(key.id, window, 300)
      assert :ok = RateLimit.warm()
      assert RateLimit.counters(key.id, window).tpm == 900
    end

    test "a reconcile straddling a minute keeps the counter the newer minute started" do
      {:ok, key, _token} =
        Keys.create_key(%{name: "rl-warm-#{System.unique_integer([:positive])}", rpm_limit: 10})

      window = RateLimit.window_key(DateTime.utc_now())
      :ok = RateLimit.apply_delta(:rpm, key.id, window + 1, 4)

      :ok = RateLimit.warm()

      assert RateLimit.counters(key.id, window + 1).rpm == 4
    end
  end
end
