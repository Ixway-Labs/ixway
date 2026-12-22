defmodule Ixway.Gateway.KeysTest do
  # The key ETS table is a single named table owned by KeyCache, so these
  # tests share global state and cannot run async.
  use Ixway.DataCase, async: false

  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Key
  alias Ixway.Gateway.Keys

  defp unique_name, do: "key-#{System.unique_integer([:positive])}"

  test "renaming a key does not move credentials minted in the same second between pages" do
    owner = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})
    scope = Scope.for_user(owner)

    keys =
      for _ <- 1..3 do
        {:ok, key, _token} = Keys.create_key(%{name: unique_name()})
        key
      end

    Repo.update_all(Key, set: [inserted_at: ~U[2026-10-29 00:00:00Z]])
    trusted = Enum.map(Keys.list_keys(), & &1.id)
    scoped = Enum.map(Keys.list_keys(scope), & &1.id)
    assert {:ok, _} = Keys.update_key(hd(keys).name, %{name: unique_name()})
    assert Enum.map(Keys.list_keys(), & &1.id) == trusted
    assert Enum.map(Keys.list_keys(scope), & &1.id) == scoped
  end

  describe "create_key/1" do
    test "returns the plaintext token once, with the ixk_ prefix" do
      {:ok, %Key{} = key, token} = Keys.create_key(%{name: unique_name()})

      assert String.starts_with?(token, "ixk_")
      assert key.status == "active"
      assert key.key_hash == Keys.hash_token(token)
    end

    test "writes through to ETS: the token authenticates before any warm" do
      name = unique_name()
      {:ok, key, token} = Keys.create_key(%{name: name})

      assert {:ok, %Key{} = cached} = Keys.authenticate(token)
      assert cached.id == key.id
      assert cached.name == name
    end

    test "budget without a window is invalid" do
      assert {:error, changeset} =
               Keys.create_key(%{name: unique_name(), budget_usd: "5.00"})

      assert %{budget_window: ["required when budget_usd is set"]} = errors_on(changeset)
    end

    test "window without a budget is invalid" do
      assert {:error, changeset} =
               Keys.create_key(%{name: unique_name(), budget_window: "daily"})

      assert %{budget_usd: ["required when budget_window is set"]} = errors_on(changeset)
    end

    test "rejects an unknown budget window" do
      assert {:error, changeset} =
               Keys.create_key(%{
                 name: unique_name(),
                 budget_usd: "5.00",
                 budget_window: "hourly"
               })

      assert %{budget_window: ["is invalid"]} = errors_on(changeset)
    end

    test "a key minted without a role is an ordinary client key" do
      {:ok, key, _token} = Keys.create_key(%{name: unique_name()})

      assert key.role == nil
    end

    test "an extraction role rides the ETS-warmed record — never a query" do
      # The iron rule (ADR-0030): the gateway classifies extraction traffic
      # from the key record it already holds, and nothing on the request path
      # touches Postgres — so the role has to be on the cached struct itself.
      {:ok, key, token} = Keys.create_key(%{name: unique_name(), role: "extraction"})

      assert {:ok, cached} = Keys.authenticate(token)
      assert cached.role == "extraction"
      assert {:ok, ^cached} = Keys.key_for_role("extraction")

      assert {:ok, _revoked} = Keys.revoke_key(key.name)
      assert Keys.key_for_role("extraction") == :error
    end

    test "rejects an unknown role" do
      assert {:error, changeset} =
               Keys.create_key(%{name: unique_name(), role: "fingerprinting"})

      assert %{role: ["is invalid"]} = errors_on(changeset)
    end

    test "a default intent rides the ETS-warmed record — never a query" do
      # Same iron rule as the role above: resolution reads the cached struct,
      # because nothing on the request path may touch Postgres.
      {:ok, _key, token} =
        Keys.create_key(%{name: unique_name(), default_intent: "ixway/auto"})

      assert {:ok, cached} = Keys.authenticate(token)
      assert cached.default_intent == "ixway/auto"
    end

    test "a key minted without one imposes no intent" do
      {:ok, key, _token} = Keys.create_key(%{name: unique_name()})

      assert key.default_intent == nil
    end

    # An empty admin field means "no imposition", and a stored blank would be
    # a name no intent can ever match — a key silently routing nowhere new.
    test "a blank default intent stores nothing" do
      {:ok, key, _token} =
        Keys.create_key(%{name: unique_name(), default_intent: "   "})

      assert key.default_intent == nil
    end

    # Intents are configuration and reload without touching a key row, so a
    # name that resolves to nothing here may resolve tomorrow. Existence is a
    # request-time question, and the request fails open when the answer is no.
    test "accepts an intent name this deployment does not configure" do
      {:ok, key, _token} =
        Keys.create_key(%{name: unique_name(), default_intent: "ixway/not-configured"})

      assert key.default_intent == "ixway/not-configured"
    end
  end

  describe "authenticate/1" do
    test "a token that was never minted fails" do
      assert Keys.authenticate("ixk_definitely-not-a-real-token") == :error
    end
  end

  describe "revoke_key/1" do
    test "fails closed: the token stops authenticating before any warm" do
      name = unique_name()
      {:ok, _key, token} = Keys.create_key(%{name: name})
      assert {:ok, _cached} = Keys.authenticate(token)

      assert {:ok, %Key{status: "revoked"}} = Keys.revoke_key(name)

      # Immediately after revoke_key returns — no sweep has run.
      assert Keys.authenticate(token) == :error
    end
  end

  describe "refresh_key/1" do
    test "applies one key's Postgres state to ETS without touching other entries" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})
      {:ok, other, _other_token} = Keys.create_key(%{name: unique_name()})

      # Change the key straight through the Repo — the ETS entry goes stale,
      # as it would on a node that did not perform the mutation.
      {:ok, _updated} =
        key
        |> Key.changeset(%{budget_usd: "9.00", budget_window: "daily"})
        |> Repo.update()

      # Canary: delete the other key's entry behind the cache's back. A full
      # warm_cache/0 would restore it; the targeted refresh must not.
      :ets.delete(Keys.table(), other.key_hash)

      assert :ok = Keys.refresh_key(key.id)

      assert {:ok, cached} = Keys.authenticate(token)
      assert Decimal.equal?(cached.budget_usd, Decimal.new("9.00"))
      assert :ets.lookup(Keys.table(), other.key_hash) == []
    end

    test "purges a key deactivated in Postgres" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})
      {:ok, _revoked} = key |> change(status: "revoked") |> Repo.update()

      # The stale ETS entry still authenticates until refreshed.
      assert {:ok, _stale} = Keys.authenticate(token)

      assert :ok = Keys.refresh_key(key.id)

      assert :ets.lookup(Keys.table(), key.key_hash) == []
      assert Keys.authenticate(token) == :error
    end

    test "an id with no row at all is a no-op, not a crash" do
      assert :ok = Keys.refresh_key(Ecto.UUID.generate())
    end
  end

  describe "warm_cache/0" do
    test "restores an active key deleted from ETS behind the cache's back" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})

      :ets.delete(Keys.table(), key.key_hash)
      # The compatibility mirror is not authentication authority. Its loss
      # cannot revoke a credential in the atomically selected snapshot.
      assert {:ok, _} = Keys.authenticate(token)

      assert :ok = Keys.warm_cache()

      assert {:ok, %Key{} = cached} = Keys.authenticate(token)
      assert cached.id == key.id
    end

    test "purges a key revoked in Postgres without an ETS delete" do
      {:ok, key, token} = Keys.create_key(%{name: unique_name()})

      # Revoke straight through the Repo — the ETS entry goes stale, as it
      # would on a node that missed the revocation broadcast.
      {:ok, _revoked} = key |> change(status: "revoked") |> Repo.update()
      assert {:ok, _stale} = Keys.authenticate(token)

      assert :ok = Keys.warm_cache()

      assert Keys.authenticate(token) == :error
    end
  end

  describe "warm_cache/0 under concurrent readers" do
    # The reconcile runs every ~30s on every node. It used to empty the role
    # table and then refill it, so an internal loopback request (classifier,
    # extraction, Ask) authenticating in that gap got a 401 on every sweep.
    @tag :regression
    test "a role key stays resolvable while the reconcile rewrites the role table" do
      {:ok, _key, _token} = Keys.create_key(%{name: unique_name(), role: "routing"})

      reader = Task.async(fn -> count_role_misses("routing", 0) end)

      for _ <- 1..300, do: :ok = Keys.warm_cache()

      send(reader.pid, :stop)
      assert Task.await(reader) == 0
    end

    test "a role no key carries any longer is pruned" do
      {:ok, key, _token} = Keys.create_key(%{name: unique_name(), role: "classification"})
      assert {:ok, _cached} = Keys.key_for_role("classification")

      Repo.update_all(from(k in Key, where: k.id == ^key.id), set: [role: nil])
      :ok = Keys.warm_cache()

      assert Keys.key_for_role("classification") == :error
    end
  end

  defp count_role_misses(role, misses) do
    receive do
      :stop -> misses
    after
      0 ->
        missed = if Keys.key_for_role(role) == :error, do: 1, else: 0
        count_role_misses(role, misses + missed)
    end
  end
end
