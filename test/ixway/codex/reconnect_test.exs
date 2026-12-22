defmodule Ixway.Codex.ReconnectTest do
  use Ixway.DataCase, async: false

  alias Ixway.Batches.Cipher
  alias Ixway.Codex.{Account, Accounts, Event}
  alias Ixway.CodexAccountFixture
  alias Ixway.Gateway.CodexAccounts, as: Cache

  defmodule Upstream do
    def usage(tokens, identity), do: CodexAccountFixture.usage(tokens, identity)
    def models(_, _), do: {:ok, ["gpt-test", "gpt-suggestion"]}
  end

  defmodule BlockingUsage do
    def usage(tokens, identity) do
      send(Process.get(:test_owner), {:usage_waiting, self()})

      receive do
        :continue -> CodexAccountFixture.usage(tokens, identity)
      after
        5000 -> {:error, :timeout}
      end
    end
  end

  setup do
    now = System.system_time(:second)
    identity = Ecto.UUID.generate()
    key = Ecto.UUID.generate()
    attrs = CodexAccountFixture.attrs(identity, key, now + 3600)
    {:ok, account} = Accounts.import(attrs)
    {:ok, account} = Accounts.sync(account.id, Upstream)

    %{attrs: attrs, account: account, identity: identity, key: key, now: now}
  end

  test "reconnect changes only credentials and verification while preserving account identity and policy",
       %{account: account, attrs: attrs, key: key} do
    current = change_account(account.id, state: "reauth_required", checked_at: nil)
    actor = Ecto.UUID.generate()

    replacement =
      fresh_login(attrs, current)
      |> Map.put("label", "A forged rename")
      |> Map.put("policy", %{"models" => ["gpt-new"], "key_ids" => [Ecto.UUID.generate()]})

    assert {:ok, reconnected} = Accounts.reconnect(account.id, replacement, actor)
    assert reconnected.id == account.id
    assert reconnected.provider_account_id == current.provider_account_id
    assert reconnected.label == current.label
    assert reconnected.policy == current.policy
    assert reconnected.state == "pending"
    assert reconnected.revision == current.revision + 1
    assert reconnected.available_models == current.available_models
    assert reconnected.quota == %{}
    assert reconnected.checked_at == nil
    assert reconnected.models_checked_at == nil
    refute Map.has_key?(reconnected, :credentials)
    refute inspect(reconnected) =~ "synthetic-refresh"
    assert Accounts.backend(reconnected) == Accounts.backend(account)
    assert {:error, _} = Cache.authorize(account.id, key, "gpt-test", :interactive)

    stored = Repo.get!(Account, account.id)
    assert {:ok, tokens} = Cipher.open(stored.credentials, "ixway/codex/account/" <> account.id)
    assert tokens == replacement["credentials"]["tokens"]
    assert stored.claim == nil
    assert stored.claim_until == nil
    assert Repo.get_by!(Event, account_id: account.id, action: "reconnected").actor_id == actor

    assert {:ok, %{state: "active"}} = Accounts.sync(account.id, Upstream)
    assert {:ok, _, _} = Cache.authorize(account.id, key, "gpt-test", :interactive)

    assert {:error, _} =
             Cache.authorize(account.id, Ecto.UUID.generate(), "gpt-test", :interactive)

    assert {:error, _} = Cache.authorize(account.id, key, "gpt-new", :interactive)
  end

  test "unchanged refresh credentials are refused even if the access token changed",
       %{account: account, attrs: attrs, identity: identity, key: key, now: now} do
    current = change_account(account.id, state: "reauth_required", checked_at: nil)

    for login <- [attrs, CodexAccountFixture.attrs(identity, key, now + 7200)] do
      assert_refused(current, replacement(login, current), :fresh_login_required)
    end
  end

  test "expired and nearly expired replacement logins are refused",
       %{account: account, identity: identity, key: key, now: now} do
    current = Repo.get!(Account, account.id)

    for expires <- [now - 1, now + 30, now + 120] do
      attrs = CodexAccountFixture.attrs(identity, key, expires) |> fresh_login(current)
      assert_refused(current, attrs, :fresh_login_required)
    end
  end

  test "different account identity, mismatched token account and missing ownership are refused",
       %{account: account, attrs: attrs, key: key, now: now} do
    current = Repo.get!(Account, account.id)
    wrong = CodexAccountFixture.attrs(Ecto.UUID.generate(), key, now + 3600)
    assert_refused(current, fresh_login(wrong, current), :account_identity_changed)

    mismatch =
      fresh_login(attrs, current)
      |> put_in(["credentials", "tokens", "account_id"], "a-different-account")

    assert_refused(current, mismatch, :invalid_codex_import)
    unowned = fresh_login(attrs, current) |> Map.put("ownership_confirmed", false)
    assert_refused(current, unowned, :invalid_codex_import)
  end

  test "a current revision is mandatory and stale changes cannot replace the login",
       %{account: account, attrs: attrs} do
    current = Repo.get!(Account, account.id)

    for revision <- [nil, 0, current.revision - 1, current.revision + 1, "01", "+1", []] do
      login = fresh_login(attrs, current) |> Map.put("expected_revision", revision)
      assert_refused(current, login, :stale_revision)
    end

    login =
      fresh_login(attrs, current)
      |> Map.put("expected_revision", Integer.to_string(current.revision))

    assert {:ok, %{state: "pending"}} = Accounts.reconnect(account.id, login)
  end

  test "an in-progress refresh claim refuses reconnect without discarding its credentials",
       %{account: account, attrs: attrs, now: now} do
    current = change_account(account.id, claim: Ecto.UUID.generate(), claim_until: now + 60)
    assert_refused(current, fresh_login(attrs, current), :busy)
  end

  test "a reconnect after an abandoned claim fences the eventual worker reply",
       %{account: account, attrs: attrs, now: now} do
    parent = self()

    task =
      Task.async(fn ->
        Process.put(:test_owner, parent)
        Accounts.sync(account.id, BlockingUsage)
      end)

    assert_receive {:usage_waiting, worker}
    current = change_account(account.id, claim_until: now - 1)
    assert {:ok, reconnected} = Accounts.reconnect(account.id, fresh_login(attrs, current))
    send(worker, :continue)
    assert {:error, :superseded} = Task.await(task)
    stored = Repo.get!(Account, account.id)
    assert stored.state == "pending"
    assert stored.revision == reconnected.revision
    assert stored.claim == nil
    assert stored.claim_until == nil
  end

  test "reconnect preserves a paused account and requires verification of a revoked account",
       %{account: account, attrs: attrs, key: key} do
    {:ok, current} = Accounts.transition(account.id, "pause")
    assert {:ok, %{state: "paused"}} = Accounts.reconnect(account.id, fresh_login(attrs, current))
    assert {:error, :inactive} = Accounts.sync(account.id, Upstream)
    assert {:error, _} = Cache.authorize(account.id, key, "gpt-test", :interactive)

    {:ok, current} = Accounts.transition(account.id, "revoke")

    assert {:ok, %{state: "pending"}} =
             Accounts.reconnect(account.id, fresh_login(attrs, current))

    assert {:error, _} = Cache.authorize(account.id, key, "gpt-test", :interactive)
  end

  defp replacement(attrs, account) do
    Map.take(attrs, ["credentials", "ownership_confirmed"])
    |> Map.put("expected_revision", account.revision)
  end

  defp fresh_login(attrs, account) do
    attrs
    |> replacement(account)
    |> put_in(
      ["credentials", "tokens", "refresh_token"],
      "fresh-synthetic-" <> Ecto.UUID.generate()
    )
  end

  defp change_account(id, changes) do
    Repo.get!(Account, id) |> Ecto.Changeset.change(changes) |> Repo.update!()
  end

  defp assert_refused(current, attrs, reason) do
    events = Repo.aggregate(Event, :count)
    assert {:error, ^reason} = Accounts.reconnect(current.id, attrs)
    assert Repo.get!(Account, current.id) == current
    assert Repo.aggregate(Event, :count) == events
  end
end
