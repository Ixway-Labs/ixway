defmodule Ixway.Codex.AccountsTest do
  alias Ixway.Batches.Cipher
  alias Ixway.Codex.AccountsTest
  use Ixway.DataCase, async: false
  alias Ixway.Codex.{Account, Accounts, Contract}
  alias Ixway.Gateway.CodexAccounts, as: Cache
  alias Ixway.Operator.Connections

  def token(account, expires) do
    body =
      Jason.encode!(%{
        "exp" => expires,
        "https://api.openai.com/auth" => %{"chatgpt_account_id" => account}
      })

    "synthetic." <> Base.url_encode64(body, padding: false) <> ".signature"
  end

  def attrs(account, key, expires) do
    %{
      "label" => "Test account",
      "ownership_confirmed" => true,
      "credentials" => %{
        "tokens" => %{
          "access_token" => token(account, expires),
          "refresh_token" => "synthetic-refresh-token"
        }
      },
      "policy" => %{
        "models" => ["gpt-test"],
        "key_ids" => [key],
        "marginal_usd_per_request" => 0,
        "scarcity_usd_per_request" => 0.02,
        "subscription_usd_per_month" => 200
      }
    }
  end

  defmodule Upstream do
    def models(_, _), do: {:ok, ["gpt-6-sol"]}

    def usage(_, _) do
      {:ok,
       %{
         "plan_type" => "pro",
         "rate_limit" => %{
           "allowed" => true,
           "limit_reached" => false,
           "primary_window" => %{
             "used_percent" => 85,
             "reset_at" => System.system_time(:second) + 300
           }
         }
       }}
    end

    def refresh(tokens) do
      {:ok, claims} = Contract.claims(tokens["access_token"])
      account = get_in(claims, ["https://api.openai.com/auth", "chatgpt_account_id"])

      {:ok,
       %{
         "access_token" => AccountsTest.token(account, System.system_time(:second) + 3600),
         "refresh_token" => "rotated-synthetic-refresh"
       }}
    end
  end

  defmodule MoreModels do
    def models(_, _), do: {:ok, ["gpt-6-sol", "new-account-model"]}
    defdelegate usage(tokens, account), to: Ixway.Codex.AccountsTest.Upstream
    defdelegate refresh(tokens), to: Ixway.Codex.AccountsTest.Upstream
  end

  defmodule FailedUsage do
    def refresh(tokens), do: Upstream.refresh(tokens)
    def usage(_, _), do: {:error, :upstream_unavailable}
  end

  defmodule FailedModels do
    def refresh(tokens), do: Upstream.refresh(tokens)
    def usage(tokens, identity), do: Upstream.usage(tokens, identity)
    def models(_, _), do: {:error, :upstream_unavailable}
  end

  defmodule BlockingUsage do
    def refresh(tokens), do: Upstream.refresh(tokens)

    def usage(tokens, identity) do
      send(Process.get(:test_owner), {:usage_waiting, self()})

      receive do
        :continue -> Upstream.usage(tokens, identity)
      after
        5000 -> {:error, :timeout}
      end
    end
  end

  setup do
    key = Ecto.UUID.generate()
    now = System.system_time(:second)
    identity = Ecto.UUID.generate()
    %{attrs: attrs(identity, key, now + 3600), key: key, now: now, identity: identity}
  end

  test "encrypted import is unavailable until verified and scoped to key/model", %{
    attrs: attrs,
    key: key
  } do
    assert {:ok, a} = Accounts.import(attrs)
    refute inspect(a) =~ "synthetic"
    stored = Repo.get!(Account, a.id)
    refute stored.credentials =~ "synthetic"
    assert {:error, _} = Cache.authorize(a.id, key, "gpt-test", :interactive)
    assert {:ok, %{state: "active"}} = Accounts.sync(a.id, Upstream)
    assert Accounts.list() |> hd() |> Map.get(:available_models) == ["gpt-6-sol"]
    assert {:ok, headers, evidence} = Cache.authorize(a.id, key, "gpt-test", :interactive)
    assert {"chatgpt-account-id", stored.provider_account_id} in headers
    assert evidence.codex_account_id == a.id
    assert {:error, _} = Cache.authorize(a.id, Ecto.UUID.generate(), "gpt-test", :interactive)
    assert {:error, _} = Cache.authorize(a.id, key, "other-model", :interactive)
    assert {:error, _} = Cache.authorize(a.id, key, "gpt-test", :batch)
    assert {:error, :account_already_imported} = Accounts.import(attrs)
  end

  test "a model discovery failure retains the last successful suggestions", %{attrs: attrs} do
    {:ok, a} = Accounts.import(attrs)
    assert {:ok, _} = Accounts.sync(a.id, Upstream)

    Repo.get!(Account, a.id)
    |> Ecto.Changeset.change(models_checked_at: System.system_time(:second) - 901)
    |> Repo.update!()

    assert {:ok, _} = Accounts.sync(a.id, FailedModels)
    assert Repo.get!(Account, a.id).available_models == ["gpt-6-sol"]
  end

  test "all-model accounts enable the account list, follow additions and preserve explicit selection",
       %{attrs: attrs} do
    restore = Ixway.RoutingChangesFixtures.install_topology!()
    on_exit(fn -> Ixway.RoutingChangesFixtures.restore_topology(restore) end)

    attrs =
      update_in(attrs, ["policy"], &Map.merge(&1, %{"model_selection" => "all", "models" => []}))

    assert {:ok, account} = Accounts.import(attrs)
    assert {:ok, _} = Connections.attach_backend(Accounts.backend(account), nil)
    assert {:ok, account} = Accounts.sync(account.id, Upstream)
    assert account.policy["models"] == ["gpt-6-sol"]
    assert {:ok, backend} = Ixway.Gateway.Registry.backend("codex-" <> account.id)
    assert backend.models == ["gpt-6-sol"]

    Repo.get!(Account, account.id)
    |> Ecto.Changeset.change(models_checked_at: System.system_time(:second) - 841)
    |> Repo.update!()

    assert {:ok, account} = Accounts.sync(account.id, MoreModels)
    assert account.policy["models"] == ["gpt-6-sol", "new-account-model"]
    assert {:ok, backend} = Ixway.Gateway.Registry.backend("codex-" <> account.id)
    assert "new-account-model" in backend.models

    assert {:ok, account} =
             Accounts.update_policy(account.id, %{
               account.policy
               | "model_selection" => "selected",
                 "models" => ["gpt-6-sol"]
             })

    Repo.get!(Account, account.id)
    |> Ecto.Changeset.change(models_checked_at: System.system_time(:second) - 901)
    |> Repo.update!()

    assert {:ok, account} = Accounts.sync(account.id, MoreModels)
    assert account.policy["models"] == ["gpt-6-sol"]
    assert {:ok, backend} = Ixway.Gateway.Registry.backend("codex-" <> account.id)
    assert backend.models == ["gpt-6-sol"]
  end

  test "pause, revoke and reimport lifecycle", %{attrs: attrs, key: key} do
    {:ok, a} = Accounts.import(attrs)
    {:ok, _} = Accounts.sync(a.id, Upstream)
    assert {:ok, %{state: "paused"}} = Accounts.transition(a.id, "pause")
    assert {:error, _} = Cache.authorize(a.id, key, "gpt-test", :interactive)
    assert {:error, :inactive} = Accounts.sync(a.id, Upstream)
    assert {:ok, _} = Accounts.transition(a.id, "resume")
    assert {:ok, _} = Accounts.sync(a.id, Upstream)
    assert {:ok, %{state: "revoked"}} = Accounts.transition(a.id, "revoke")
    assert Repo.get!(Account, a.id).credentials == nil
    assert {:error, :reimport_required} = Accounts.transition(a.id, "resume")
    assert {:ok, %{state: "pending"}} = Accounts.reimport(a.id, attrs)
    assert {:error, :not_found} = Accounts.transition("bad-id", "pause")
  end

  test "rotated token survives subsequent quota failure", %{
    attrs: attrs,
    now: now,
    identity: identity
  } do
    attrs = put_in(attrs, ["credentials", "tokens", "access_token"], token(identity, now - 1))
    {:ok, a} = Accounts.import(attrs)
    assert {:ok, %{state: "pending"}} = Accounts.sync(a.id, FailedUsage)
    stored = Repo.get!(Account, a.id)
    assert stored.token_expires_at > now + 3000

    assert {:ok, data} =
             Cipher.open(stored.credentials, "ixway/codex/account/" <> a.id)

    assert data["refresh_token"] == "rotated-synthetic-refresh"
  end

  test "a failing quota check is kept for display and cleared by the next success", %{
    attrs: attrs
  } do
    {:ok, a} = Accounts.import(attrs)
    assert Accounts.last_failure(a) == nil

    assert {:ok, failed} = Accounts.sync(a.id, FailedUsage)
    assert failed.state == "pending"
    assert {:check_failed, "upstream_unavailable", at} = Accounts.last_failure(failed)
    assert is_integer(at)

    assert {:ok, recovered} = Accounts.sync(a.id, Upstream)
    assert recovered.state == "active"
    assert Accounts.last_failure(recovered) == nil
    refute Map.has_key?(recovered.quota, "sync_error")

    assert {:ok, reported} = Accounts.report_failure(a.id, recovered.revision, 401)
    assert Accounts.last_failure(reported) == {:provider_status, 401}
  end

  test "abandoned refresh is quarantined", %{attrs: attrs, now: now} do
    {:ok, a} = Accounts.import(attrs)

    Repo.get!(Account, a.id)
    |> Ecto.Changeset.change(claim: Ecto.UUID.generate(), claim_until: now - 1)
    |> Repo.update!()

    assert {:ok, %{state: "reauth_required"}} = Accounts.sync(a.id, Upstream)
  end

  test "refresh claim is exclusive and revocation fences its eventual reply", %{attrs: attrs} do
    {:ok, a} = Accounts.import(attrs)
    parent = self()

    task =
      Task.async(fn ->
        Process.put(:test_owner, parent)
        Accounts.sync(a.id, BlockingUsage)
      end)

    assert_receive {:usage_waiting, worker}
    assert {:error, :busy} = Accounts.sync(a.id, Upstream)
    assert {:ok, %{state: "revoked"}} = Accounts.transition(a.id, "revoke")
    send(worker, :continue)
    assert {:error, :superseded} = Task.await(task)
    assert Repo.get!(Account, a.id).credentials == nil
  end

  test "failure during a quota poll is retained durably, then independently rechecked", %{
    attrs: attrs,
    key: key
  } do
    {:ok, a} = Accounts.import(attrs)
    {:ok, a} = Accounts.sync(a.id, Upstream)
    parent = self()

    task =
      Task.async(fn ->
        Process.put(:test_owner, parent)
        Accounts.sync(a.id, BlockingUsage)
      end)

    assert_receive {:usage_waiting, worker}
    assert {:ok, _} = Accounts.report_failure(a.id, a.revision, 401)
    send(worker, :continue)
    assert {:ok, %{state: "pending"}} = Task.await(task)
    assert {:error, _} = Cache.authorize(a.id, key, "gpt-test", :interactive)
    assert {:ok, %{state: "active"}} = Accounts.sync(a.id, Upstream)
    assert {:ok, _, _} = Cache.authorize(a.id, key, "gpt-test", :interactive)
    stored = Repo.get!(Account, a.id)

    assert {:ok, %{"refresh_token" => "rotated-synthetic-refresh"}} =
             Cipher.open(stored.credentials, "ixway/codex/account/" <> a.id)

    assert {:error, :superseded} = Accounts.report_failure(a.id, a.revision, 429)
  end

  test "block survives cache repair but cannot poison a later revision", %{attrs: attrs, key: key} do
    {:ok, a} = Accounts.import(attrs)
    {:ok, a} = Accounts.sync(a.id, Upstream)
    Cache.block(a.id, a.revision, 429)
    Accounts.warm()
    assert {:error, _} = Cache.authorize(a.id, key, "gpt-test", :interactive)
    {:ok, fresh} = Accounts.sync(a.id, Upstream)
    assert fresh.revision > a.revision
    Cache.block(a.id, a.revision, 401)
    assert {:ok, _, _} = Cache.authorize(a.id, key, "gpt-test", :interactive)
  end

  test "batch reserve and quota reset inform forecasts, not authorization", %{
    attrs: attrs,
    now: now
  } do
    {:ok, a} = Accounts.import(attrs)
    {:ok, _} = Accounts.sync(a.id, Upstream)
    current = Cache.economic(a.id, now)
    assert current["account_available"]
    refute current["batch_account_available"]
    assert_in_delta current["request_cost_usd"], 0.017, 0.000001
    assert current["subscription_usd_per_month"] == 200
    future = Cache.economic(a.id, now + 301)
    assert future["quota_forecast"]
    assert future["batch_account_available"]
    assert future["request_cost_usd"] == 0
  end

  test "a short-window reset retains the independent longer-window constraint", %{
    attrs: attrs,
    now: now
  } do
    {:ok, a} = Accounts.import(attrs)
    {:ok, _} = Accounts.sync(a.id, Upstream)
    snapshot = Cache.get(a.id)
    primary = hd(snapshot.quota["windows"])
    secondary = %{"used_percent" => 10, "reset_at" => now + 604_800}
    Cache.put(a.id, put_in(snapshot, [:quota, "windows"], [primary, secondary]))
    future = Cache.economic(a.id, primary["reset_at"])
    assert future["quota_forecast"]
    assert future["projected_quota_used_percent"] == 10
    assert future["batch_account_available"]
    assert_in_delta future["request_cost_usd"], 0.002, 0.000001
    secondary = %{secondary | "used_percent" => 90}
    Cache.put(a.id, put_in(snapshot, [:quota, "windows"], [primary, secondary]))
    refute Cache.economic(a.id, primary["reset_at"])["batch_account_available"]
  end

  test "malformed imports and quota are refused", %{attrs: attrs, now: now} do
    assert {:error, _} = Accounts.import(Map.put(attrs, "ownership_confirmed", false))
    assert {:error, _} = Accounts.import(put_in(attrs, ["policy", "models"], ["*"]))

    assert {:error, _} =
             Accounts.import(put_in(attrs, ["credentials", "tokens", "account_id"], "different"))

    assert {:error, _} = Contract.quota(%{}, now)

    assert {:error, _} =
             Contract.quota(
               %{
                 "rate_limit" => %{
                   "primary_window" => %{"used_percent" => 0, "reset_at" => now - 1}
                 }
               },
               now
             )
  end
end
