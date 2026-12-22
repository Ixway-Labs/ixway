defmodule Ixway.Gateway.KeyCacheTest do
  # KeyCache is a named singleton owning the shared named ETS tables, so these
  # tests share global state and cannot run async.
  use Ixway.DataCase, async: false

  alias Ixway.Access
  alias Ixway.Gateway.{Key, KeyCache, Keys, ProfileAccess}

  defp unique_name, do: "key-cache-#{System.unique_integer([:positive])}"

  # Waits for the running KeyCache to have handled everything sent so far.
  defp sync, do: :sys.get_state(KeyCache)
  defp await(fun), do: Ixway.TestSync.await(KeyCache, fun, 3_000)

  test "await_idle waits for authorization work queued behind its own call" do
    {:ok, key, token} = Keys.create_key_system(%{name: unique_name()})
    assert {:ok, _} = Keys.authenticate(token)
    assert :ok = KeyCache.await_idle()
    Repo.update!(change(key, status: "revoked"))
    cache = Process.whereis(KeyCache)
    waiter = make_ref()

    assert {:ok, :queued} =
             Repo.transaction(fn ->
               # Pin the shared connection until the scheduling assertions
               # finish. The task must perform its real DB read afterward.
               Access.lock!()
               :ok = :sys.suspend(cache)

               try do
                 # Suspension fixes the mailbox order: the idle call is
                 # already queued when access_changed sends its self-message.
                 send(cache, {:access_changed, :all, nil})
                 send(cache, {:"$gen_call", {self(), waiter}, :await_idle})
               after
                 :ok = :sys.resume(cache)
               end

               state = :sys.get_state(cache)
               assert {self(), waiter} in state.idle_waiters
               assert state.refresh_pending or is_reference(state.sweep_ref)
               refute_received {^waiter, :ok}
               assert Keys.authenticate(token) == :error
               :queued
             end)

    assert_receive {^waiter, :ok}, 3_000
    assert :sys.get_state(cache).sweep_ref == nil
    assert :ets.lookup(Keys.table(), key.key_hash) == []
    assert Keys.authenticate(token) == :error
  end

  describe "remote {:key_updated, id}" do
    test "invalidates immediately and reconciles in an off-path task" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})
      {:ok, other, _other_token} = Keys.create_key(%{name: unique_name()})

      # Change the key straight through the Repo, as a remote node's mutation
      # would appear here: Postgres updated, local ETS stale.
      {:ok, _updated} =
        key
        |> Key.changeset(%{budget_usd: "9.00", budget_window: "daily"})
        |> Repo.update()

      # Authority is selected independently of this compatibility mirror.
      :ets.delete(Keys.table(), other.key_hash)

      send(KeyCache, {Keys, :other@node, {:key_updated, key.id}})
      _ = sync()

      await(fn -> match?({:ok, %{budget_usd: %Decimal{}}}, Keys.authenticate(token)) end)
      assert {:ok, cached} = Keys.authenticate(token)
      assert Decimal.equal?(cached.budget_usd, Decimal.new("9.00"))
      assert :ets.lookup(Keys.table(), other.key_hash) != []
    end

    test "purges a key deactivated in Postgres" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})
      {:ok, _revoked} = key |> change(status: "revoked") |> Repo.update()
      assert {:ok, _stale} = Keys.authenticate(token)

      send(KeyCache, {Keys, :other@node, {:key_updated, key.id}})
      _ = sync()
      await(fn -> Keys.authenticate(token) == :error end)

      assert :ets.lookup(Keys.table(), key.key_hash) == []
      assert Keys.authenticate(token) == :error
    end

    test "a default intent set on another node reaches this node's ETS" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})
      assert {:ok, %Key{default_intent: nil}} = Keys.authenticate(token)

      {:ok, _updated} =
        key
        |> Key.changeset(%{default_intent: "ixway/auto"})
        |> Repo.update()

      send(KeyCache, {Keys, :other@node, {:key_updated, key.id}})
      _ = sync()
      await(fn -> match?({:ok, %{default_intent: "ixway/auto"}}, Keys.authenticate(token)) end)

      assert {:ok, cached} = Keys.authenticate(token)
      assert cached.default_intent == "ixway/auto"
    end

    test "a remotely restricted key loses ordinary routing authority after refresh" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})
      assert {:ok, %Key{allowed_intents: nil}} = Keys.authenticate(token)
      key |> change(allowed_intents: []) |> Repo.update!()
      send(KeyCache, {Keys, :other@node, {:key_updated, key.id}})
      sync()
      await(fn -> match?({:ok, %{allowed_intents: []}}, Keys.authenticate(token)) end)
      assert {:ok, %{allowed_intents: []} = cached} = Keys.authenticate(token)

      assert {:error, :profile_forbidden} =
               ProfileAccess.authorize(cached, %{intent: nil})
    end

    test "local-origin broadcasts are not re-applied" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})

      {:ok, _updated} =
        key
        |> Key.changeset(%{budget_usd: "9.00", budget_window: "daily"})
        |> Repo.update()

      send(KeyCache, {Keys, node(), {:key_updated, key.id}})
      _ = sync()

      # The mutation above deliberately skipped the local ETS write; a
      # local-origin broadcast must not paper over that (local mutations
      # apply their own ETS write before broadcasting).
      assert {:ok, cached} = Keys.authenticate(token)
      assert is_nil(cached.budget_usd)
    end
  end

  describe "sweep" do
    # These drive the handle_info callbacks in the test process with crafted
    # state: the sweep task's monitor then lands in this mailbox, and armed
    # timers target this process, so both are observable without touching the
    # running singleton.

    test "runs the reconcile in a task and re-arms when it completes" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})
      :ets.delete(Keys.table(), key.key_hash)
      assert {:ok, _} = Keys.authenticate(token)

      assert {:noreply, %{sweep_ref: ref} = running} =
               KeyCache.handle_info(:sweep, %{sweep_ref: nil, sweep_timer: nil})

      assert is_reference(ref)
      # Nothing is armed while the sweep runs — completion re-arms.
      assert running.sweep_timer == nil

      assert_receive {:projection_ready, _ticket, rows, started}, 1_000
      assert Enum.any?(rows, fn {row, _} -> row.id == key.id end)
      assert started <= System.monotonic_time(:millisecond)

      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 1_000

      # This synthetic callback does not own the ETS snapshot; publication
      # runs through the real GenServer only after receiving projection_ready.
      assert :ets.lookup(Keys.table(), key.key_hash) == []

      assert {:noreply, idle} =
               KeyCache.handle_info({:DOWN, ref, :process, self(), :normal}, running)

      assert idle.sweep_ref == nil
      assert is_integer(Process.read_timer(idle.sweep_timer))
      Process.cancel_timer(idle.sweep_timer)
    end

    test "a sweep that crashes still re-arms the next sweep" do
      ref = make_ref()

      assert {:noreply, state} =
               KeyCache.handle_info(
                 {:DOWN, ref, :process, self(), :killed},
                 %{sweep_ref: ref, sweep_timer: nil}
               )

      assert state.sweep_ref == nil
      assert is_integer(Process.read_timer(state.sweep_timer))
      Process.cancel_timer(state.sweep_timer)
    end

    test "a :sweep arriving while one is in flight does not start another" do
      state = %{sweep_ref: make_ref(), sweep_timer: nil}

      assert {:noreply, %{sweep_ref: ref, refresh_pending: true}} =
               KeyCache.handle_info(:sweep, state)

      assert ref == state.sweep_ref
    end

    test "a DOWN that is not the running sweep does not re-arm" do
      state = %{sweep_ref: make_ref(), sweep_timer: nil}

      assert {:noreply, ^state} =
               KeyCache.handle_info({:DOWN, make_ref(), :process, self(), :normal}, state)
    end
  end
end
