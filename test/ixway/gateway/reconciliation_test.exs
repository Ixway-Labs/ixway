defmodule Ixway.Gateway.ReconciliationTest do
  use Ixway.DataCase, async: false

  alias Ixway.Accounts.AuthAttempts
  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Budget, Keys, RateLimit}
  alias Ixway.Observe.RequestRecord

  test "telemetry authentication reuses its current joined project without a second lookup" do
    {:ok, credential, token} =
      Execution.create_credential(
        Project.default_id(),
        %{name: "joined-#{System.unique_integer([:positive])}"}
      )

    assert queries(fn ->
             assert {:ok, ^credential, _project} = Execution.authenticate(token, "traces")
           end) == 1

    Repo.update!(Ecto.Changeset.change(credential, status: "revoked"))
    assert queries(fn -> assert :error = Execution.authenticate(token, "traces") end) == 1
  end

  @tag :capture_log
  test "a Hammer restart rehydrates counters before new key authority can serve" do
    alias Ixway.Gateway.KeyCache

    {:ok, key, token} =
      Keys.create_key(%{name: "cold-#{System.unique_integer([:positive])}", rpm_limit: 1})

    request!(key, DateTime.utc_now(), %{})
    :ok = KeyCache.await_idle()
    previous = :sys.get_state(KeyCache)
    old_pid = Process.whereis(KeyCache)
    warm = Application.fetch_env!(:ixway, :warm_caches)
    parent = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ixway, :repo, :query],
      fn _, _, metadata, _ ->
        if String.contains?(metadata.query, "input_includes_cached") do
          send(parent, {:rehydrating, self()})

          receive do
            {:continue, ^ref} -> :ok
          after
            5_000 -> :ok
          end
        end
      end,
      nil
    )

    Application.put_env(:ixway, :warm_caches, true)

    try do
      Process.exit(:ets.info(Ixway.RateLimiter.table(), :owner), :kill)
      assert_receive {:rehydrating, warming}, 3_000

      try do
        refute warming == old_pid
        assert Keys.authenticate(token) == {:error, :authority_unavailable}
      after
        send(warming, {:continue, ref})
      end

      Ixway.TestSync.await(KeyCache, fn -> match?({:ok, _}, Keys.authenticate(token)) end, 3_000)
      assert {:error, {:rate_limited, _, :rpm, _}} = RateLimit.check_and_admit(key)
    after
      :telemetry.detach(ref)
      Application.put_env(:ixway, :warm_caches, warm)

      :sys.replace_state(KeyCache, fn state ->
        if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)
        %{state | sweep_enabled: previous.sweep_enabled, sweep_timer: nil}
      end)
    end
  end

  test "reconciliation query count is bounded by window kinds, not credential count" do
    {now, {keys, counts}} =
      in_one_minute(fn now ->
        keys =
          for index <- 1..36 do
            {:ok, key, _token} =
              Keys.create_key(%{
                name: "grouped-#{System.unique_integer([:positive])}",
                rpm_limit: 100,
                tpm_limit: 1_000,
                budget_usd: "5",
                budget_window: Enum.at(["daily", "weekly", "monthly"], rem(index, 3))
              })

            key
          end

        for key <- keys do
          request!(key, now, %{"input_tokens" => 100, "output_tokens" => 20})
        end

        {keys,
         [
           queries(fn -> RateLimit.warm(keys) end),
           queries(fn -> Budget.warm(keys) end),
           queries(fn -> Budget.warm(keys) end)
         ]}
      end)

    assert counts == [1, 9, 3]

    for key <- keys do
      assert RateLimit.counters(key.id, RateLimit.window_key(now)) == %{rpm: 1, tpm: 120}
      assert Budget.spent_micro(key.id, Budget.window_key(key.budget_window, now)) == 1_250_000
    end
  end

  test "grouped TPM agrees with settlement for missing, inclusive and exclusive cache usage" do
    usages = [
      nil,
      %{},
      %{"input_tokens" => 20, "cache_read_tokens" => 50, "output_tokens" => 3},
      %{
        "input_tokens" => 70,
        "input_includes_cached" => true,
        "cache_read_tokens" => 50,
        "output_tokens" => 3
      },
      %{
        "input_tokens" => 1,
        "input_includes_cached" => true,
        "cache_read_tokens" => 50,
        "cache_write_5m_tokens" => 10,
        "output_tokens" => 3
      },
      %{
        "input_tokens" => nil,
        "usage_complete" => false,
        "cache_write_tokens" => 7,
        "cache_write_5m_tokens" => 10,
        "cache_write_1h_tokens" => 11,
        "output_tokens" => 3,
        "reasoning_tokens" => 100
      }
    ]

    {now, keys} =
      in_one_minute(fn now ->
        keys =
          for usage <- usages do
            {:ok, key, _} =
              Keys.create_key(%{
                name: "usage-#{System.unique_integer([:positive])}",
                tpm_limit: 100
              })

            request!(key, now, usage)
            RateLimit.record_usage(%{key | id: "settlement:" <> key.id}, usage, now)
            key
          end

        assert :ok = RateLimit.warm(keys)
        keys
      end)

    window = RateLimit.window_key(now)

    for key <- keys do
      assert RateLimit.counters(key.id, window).tpm ==
               RateLimit.counters("settlement:" <> key.id, window).tpm
    end
  end

  test "budget reconciliation does not reopen pending spend or erase a newer calendar window" do
    {:ok, key, _} =
      Keys.create_key(%{
        name: "pending-#{System.unique_integer([:positive])}",
        budget_usd: "5",
        budget_window: "daily"
      })

    now = DateTime.utc_now()
    current = Budget.window_key("daily", now)
    next = Budget.window_key("daily", Budget.window_end("daily", now))
    request!(key, now, %{})
    Budget.record_spend(key.id, current, 2_000_000)
    Budget.record_spend(key.id, next, 50)

    assert :ok = Budget.warm([key])
    assert Budget.spent_micro(key.id, current) == 2_000_000
    assert Budget.spent_micro(key.id, next) == 50
  end

  test "only exhausted authentication budgets bypass SQL, and a lost cache cannot grant allowance" do
    subject = "deny-cache-#{System.unique_integer([:positive])}"
    for _ <- 1..10, do: assert(AuthAttempts.allow?(:mfa, subject))
    assert queries(fn -> refute AuthAttempts.allow?(:mfa, subject) end) == 1
    assert queries(fn -> for _ <- 1..100, do: refute(AuthAttempts.allow?(:mfa, subject)) end) == 0

    key = :crypto.hash(:sha256, :erlang.term_to_binary({:mfa, subject}))
    Ixway.RateLimiter.block_until({:auth, key}, 0)
    assert queries(fn -> refute AuthAttempts.allow?(:mfa, subject) end) == 1
    assert queries(fn -> assert AuthAttempts.allow?(:mfa, subject <> "-new") end) == 1
    assert queries(fn -> assert AuthAttempts.allow?(:mfa, subject <> "-new") end) == 1
  end

  # `RateLimit.warm/1` reconciles the wall-clock minute it runs in, while
  # these fixtures record requests at `now`. A loaded runner can cross a
  # minute boundary in between, so the body runs again with fresh keys.
  defp in_one_minute(fun) do
    now = DateTime.utc_now()
    result = fun.(now)

    if RateLimit.window_key(DateTime.utc_now()) == RateLimit.window_key(now),
      do: {now, result},
      else: in_one_minute(fun)
  end

  defp queries(fun) do
    parent = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ixway, :repo, :query],
      fn _, _, _, _ ->
        if self() == parent, do: send(parent, {:query, ref})
      end,
      nil
    )

    try do
      fun.()
      query_count(ref, 0)
    after
      :telemetry.detach(ref)
    end
  end

  defp query_count(ref, count) do
    receive do
      {:query, ^ref} -> query_count(ref, count + 1)
    after
      0 -> count
    end
  end

  defp request!(key, now, usage) do
    Repo.insert!(%RequestRecord{
      virtual_key_id: key.id,
      status: "ok",
      requested_at: now,
      usage: usage,
      cost_usd: Decimal.new("1.25"),
      idempotency_key: :crypto.strong_rand_bytes(32),
      chain_id: "reconcile:" <> key.id,
      chain_seq: 1,
      row_hash: :crypto.strong_rand_bytes(32),
      inserted_at: now
    })
  end
end
