defmodule Ixway.Codex.SyncRecoveryTest do
  use Ixway.DataCase, async: false

  alias Ixway.Batches.Cipher
  alias Ixway.Codex.{Account, Accounts, Event}
  alias Ixway.CodexAccountFixture
  alias Ixway.Repo

  defmodule Retryable do
    def refresh(_),
      do: {:error, %{"code" => "connection_not_established", "recovery" => "retryable"}}
  end

  defmodule Rejected do
    def refresh(_),
      do:
        {:error,
         %{"code" => "refresh_token_reused", "recovery" => "reauth_required", "status" => 400}}
  end

  defmodule Ambiguous do
    def refresh(_), do: {:error, %{"code" => "upstream_unavailable", "recovery" => "ambiguous"}}
  end

  defmodule Misconfigured do
    def refresh(_),
      do: {:error, %{"code" => "invalid_client", "recovery" => "configuration", "status" => 400}}
  end

  defmodule PausedExchange do
    def refresh(_tokens) do
      send(Process.get(:test_owner), {:exchange_started, self()})

      receive do
        :finish_exchange -> {:error, %{"code" => "timeout", "recovery" => "ambiguous"}}
      end
    end
  end

  setup do
    now = System.system_time(:second)
    attrs = CodexAccountFixture.attrs(Ecto.UUID.generate(), Ecto.UUID.generate(), now - 1)
    {:ok, account} = Accounts.import(attrs)
    %{account: account, now: now}
  end

  test "a refresh that never connected retains its credentials and retries", %{account: account} do
    before = Repo.get!(Account, account.id)

    assert {:ok, %{state: "pending", last_sync_error: error}} =
             Accounts.sync(account.id, Retryable)

    assert error["operation"] == "refresh"
    assert error["code"] == "connection_not_established"
    after_sync = Repo.get!(Account, account.id)
    assert after_sync.credentials == before.credentials
    assert after_sync.claim == nil
    assert after_sync.claim_stage == nil
    assert {:ok, %{state: "pending"}} = Accounts.sync(account.id, Retryable)
  end

  test "terminal and ambiguous exchanges require sign-in and cannot be replayed", %{
    account: account
  } do
    for {client, code, recovery} <- [
          {Rejected, "refresh_token_reused", "reauth_required"},
          {Ambiguous, "upstream_unavailable", "ambiguous"}
        ] do
      Repo.get!(Account, account.id) |> Ecto.Changeset.change(state: "pending") |> Repo.update!()

      assert {:ok, %{state: "reauth_required", last_sync_error: error}} =
               Accounts.sync(account.id, client)

      assert error["code"] == code
      assert error["recovery"] == recovery
      assert {:error, :inactive} = Accounts.sync(account.id, client)

      assert Repo.one(
               from e in Event,
                 where: e.account_id == ^account.id,
                 order_by: [desc: e.id],
                 limit: 1
             ).details == error
    end
  end

  @tag :regression
  test "pausing during rotation fences the late reply and prevents replay on resume", ctx do
    owner = self()

    task =
      Task.async(fn ->
        Process.put(:test_owner, owner)
        Accounts.sync(ctx.account.id, PausedExchange)
      end)

    assert_receive {:exchange_started, worker}
    assert {:ok, %{state: "paused"}} = Accounts.transition(ctx.account.id, "pause")
    send(worker, :finish_exchange)
    assert {:error, :superseded} = Task.await(task)
    assert {:ok, %{state: "paused"}} = Accounts.update_policy(ctx.account.id, ctx.account.policy)
    assert {:error, :reimport_required} = Accounts.transition(ctx.account.id, "resume")
    assert {:error, :inactive} = Accounts.sync(ctx.account.id, Retryable)
  end

  test "a policy edit cannot release an abandoned rotating or legacy claim", ctx do
    for stage <- [nil, "refreshing"] do
      Repo.get!(Account, ctx.account.id)
      |> Ecto.Changeset.change(
        state: "pending",
        claim: Ecto.UUID.generate(),
        claim_until: ctx.now - 1,
        claim_stage: stage
      )
      |> Repo.update!()

      assert {:ok, %{state: "reauth_required"}} =
               Accounts.update_policy(ctx.account.id, ctx.account.policy)

      assert {:error, :inactive} = Accounts.sync(ctx.account.id, Retryable)
    end
  end

  test "invalid client is configuration trouble rather than a request for user login", %{
    account: account
  } do
    assert {:ok, %{state: "pending", last_sync_error: error}} =
             Accounts.sync(account.id, Misconfigured)

    assert error["recovery"] == "configuration"
    assert error["code"] == "invalid_client"
  end

  test "an expired quota-only claim is replaced without quarantine", %{account: account, now: now} do
    Repo.get!(Account, account.id)
    |> Ecto.Changeset.change(
      claim: Ecto.UUID.generate(),
      claim_until: now - 1,
      claim_stage: "checking",
      token_expires_at: now + 3600
    )
    |> Repo.update!()

    assert {:ok, %{state: "active"}} = Accounts.sync(account.id, CodexAccountFixture)
    assert Repo.get!(Account, account.id).claim_stage == nil
  end

  test "a saved rotation can recover after the quota worker exits", %{account: account, now: now} do
    before = Repo.get!(Account, account.id)
    assert {:ok, tokens} = Cipher.open(before.credentials, "ixway/codex/account/" <> account.id)
    replacement = Map.put(tokens, "refresh_token", "saved-replacement-refresh-token")

    Repo.get!(Account, account.id)
    |> Ecto.Changeset.change(
      credentials: Cipher.seal(replacement, "ixway/codex/account/" <> account.id),
      claim: Ecto.UUID.generate(),
      claim_until: now - 1,
      claim_stage: "checking",
      token_expires_at: now + 3600
    )
    |> Repo.update!()

    assert {:ok, %{state: "active"}} = Accounts.sync(account.id, CodexAccountFixture)

    assert {:ok, ^replacement} =
             Cipher.open(
               Repo.get!(Account, account.id).credentials,
               "ixway/codex/account/" <> account.id
             )
  end

  test "unknown legacy claims and in-flight exchanges remain quarantined", %{
    account: account,
    now: now
  } do
    for stage <- [nil, "refreshing"] do
      Repo.get!(Account, account.id)
      |> Ecto.Changeset.change(
        state: "pending",
        claim: Ecto.UUID.generate(),
        claim_until: now - 1,
        claim_stage: stage
      )
      |> Repo.update!()

      assert {:ok, %{state: "reauth_required", last_sync_error: error}} =
               Accounts.sync(account.id, CodexAccountFixture)

      assert error["code"] == "abandoned_refresh"
    end
  end
end
