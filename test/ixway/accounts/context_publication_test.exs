defmodule Ixway.Accounts.ContextPublicationTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  import Ixway.BillingFixtures

  alias Ixway.{Access, Commands, Repo, Subscriptions}
  alias Ixway.Accounts.Scope
  alias Ixway.Billing.{Document, Governance}
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Gateway.{Backend, BillingPolicy, Registry, Subscription, SubscriptionQuota}
  alias Ixway.Gateway.CodexAccounts, as: CodexCache
  alias Ixway.Pricing.{PriceRow, Table}
  alias Ixway.Subscriptions.Observation

  setup :setup_authority

  setup do
    %{caller: user_fixture(%{role: "owner"}) |> Scope.for_user()}
  end

  defp checked(caller, fun) do
    Commands.run(caller, &Access.allowed?(&1, :operator_manage), fun, fn -> :refused end)
  end

  test "a rolled-back billing activation never publishes approved financial authority", %{
    caller: caller
  } do
    scope = BillingPolicy.scope(nil)
    {:ok, doc} = Governance.propose(scope, "tariff", tariff("3"), "user:owner")

    {:ok, _} =
      Governance.transition(scope, doc.id, "customer_approve", doc.revision, "user:owner")

    {:ok, _} =
      Governance.transition(scope, doc.id, "platform_approve", doc.revision, "user:owner")

    Phoenix.PubSub.subscribe(Ixway.PubSub, Governance.topic())

    assert :refused =
             checked(caller, fn ->
               assert {:ok, %{state: "active"}} =
                        Governance.transition(
                          scope,
                          doc.id,
                          "activate",
                          doc.revision,
                          "user:owner"
                        )

               refute BillingPolicy.get(scope)["tariffs"][doc.subject]
               refute_received :billing_changed
               Repo.rollback(:forced_failure)
             end)

    assert Repo.get!(Document, doc.id).state == "approved"
    refute BillingPolicy.get(scope)["tariffs"][doc.subject]
    refute_received :billing_changed
  end

  test "subscription observations reach inference only after the outer command commits", %{
    caller: caller
  } do
    old = Application.get_env(:ixway, Ixway.Gateway)

    config = %{
      id: "publication-#{Ecto.UUID.generate()}",
      provider: :openai,
      dialect: :openai_chat,
      base_url: "https://example.invalid",
      models: ["model"],
      auth: {:bearer, "synthetic-credential"},
      subscription: %{}
    }

    Application.put_env(:ixway, Ixway.Gateway, backends: [config], aliases: [], intents: [])
    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, old)
      Registry.reload()
    end)

    backend = Backend.from_config!(config)
    identity = Subscription.identity(backend)
    now = System.system_time(:second)

    quota = %{
      "observed_at" => now,
      "source" => "test",
      "windows" => [%{"name" => "hour", "used_percent" => 10, "reset_at" => now + 300}]
    }

    Phoenix.PubSub.subscribe(Ixway.PubSub, SubscriptionQuota.topic())

    assert :refused =
             checked(caller, fn ->
               assert {:ok, _} = Subscriptions.observe(backend.id, quota)
               refute SubscriptionQuota.lookup(backend.id, identity)
               Repo.rollback(:forced_failure)
             end)

    refute Repo.get_by(Observation, backend_id: backend.id)
    refute SubscriptionQuota.lookup(backend.id, identity)
    refute_received {:subscription_observed, _}

    assert {:ok, _} =
             checked(caller, fn ->
               result = Subscriptions.observe(backend.id, quota)
               refute SubscriptionQuota.lookup(backend.id, identity)
               result
             end)

    assert %{"observed_at" => ^now} = SubscriptionQuota.lookup(backend.id, identity)
    assert_received {:subscription_observed, _}
  end

  test "a rolled-back Codex import cannot publish a credential or queue its exchange", %{
    caller: caller
  } do
    identity = Ecto.UUID.generate()

    claims =
      Jason.encode!(%{
        "exp" => System.system_time(:second) + 3600,
        "https://api.openai.com/auth" => %{"chatgpt_account_id" => identity}
      })

    token = "synthetic." <> Base.url_encode64(claims, padding: false) <> ".signature"

    attrs = %{
      "label" => "Publication test",
      "ownership_confirmed" => true,
      "credentials" => %{
        "tokens" => %{"access_token" => token, "refresh_token" => "synthetic-refresh-token"}
      },
      "policy" => %{"models" => ["model"], "key_ids" => [Ecto.UUID.generate()]}
    }

    Phoenix.PubSub.subscribe(Ixway.PubSub, CodexAccounts.topic())

    assert :refused =
             checked(caller, fn ->
               assert {:ok, account} = CodexAccounts.import(attrs)
               send(self(), {:imported_id, account.id})
               refute CodexCache.get(account.id)
               Repo.rollback(:forced_failure)
             end)

    assert_received {:imported_id, id}
    refute Repo.get(Ixway.Codex.Account, id)
    refute Repo.exists?(from j in Oban.Job, where: fragment("?->>'account_id'", j.args) == ^id)
    refute CodexCache.get(id)
    refute_received {:codex_accounts_changed, _}
  end

  test "a rolled-back price declaration cannot refresh or broadcast speculative prices", %{
    caller: caller
  } do
    pattern = "publication-#{Ecto.UUID.generate()}"

    attrs = %{
      pattern: pattern,
      usage_type: "input",
      usd_per_million: "3",
      provenance: "override",
      source_ref: "test",
      effective_from: DateTime.utc_now(:second)
    }

    Phoenix.PubSub.subscribe(Ixway.PubSub, Table.topic())

    assert :refused =
             checked(caller, fn ->
               assert {:ok, _} = Table.declare(attrs)
               refute_received {Table, _, :pricing_refresh}
               Repo.rollback(:forced_failure)
             end)

    refute Repo.get_by(PriceRow, pattern: pattern)
    refute_received {Table, _, :pricing_refresh}
  end
end
