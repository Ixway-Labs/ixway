defmodule Ixway.Codex.BankedRedemptionTest do
  use Ixway.DataCase, async: false

  alias Ixway.Accounts.Scope
  alias Ixway.Codex.{Account, Accounts, Event, ResetCredits}
  alias Ixway.CodexAccountFixture
  alias Ixway.Gateway
  alias Ixway.Gateway.{Keys, Registry}

  defmodule Provider do
    def usage(_, id) do
      %{refresh: refresh} = Process.get(__MODULE__)
      redeemed? = Process.get(:redeemed, false)

      {:ok,
       %{
         "account_id" => id,
         "plan_type" => "pro",
         "rate_limit" => %{
           "allowed" => redeemed?,
           "limit_reached" => not redeemed?,
           "secondary_window" => %{
             "used_percent" => if(redeemed?, do: 0, else: 100),
             "reset_at" => if(redeemed?, do: refresh + 86_400, else: refresh),
             "limit_window_seconds" => 604_800
           }
         },
         "rate_limit_reset_credits" => %{"available_count" => if(redeemed?, do: 0, else: 1)}
       }}
    end

    def reset_credits(_, _) do
      %{refresh: refresh} = Process.get(__MODULE__)

      {:ok,
       %{
         "available_count" => 1,
         "credits" => [
           %{
             "id" => "banked-credit",
             "status" => "available",
             "reset_type" => "codex_rate_limits",
             "expires_at" => refresh |> DateTime.from_unix!() |> DateTime.to_iso8601()
           }
         ]
       }}
    end

    def consume_reset(_, _, id, request) do
      %{parent: parent, outcome: outcome} = Process.get(__MODULE__)
      send(parent, {:consumed, id, request})

      if outcome == :confirmed do
        Process.put(:redeemed, true)
        {:ok, %{"code" => "reset", "windows_reset" => 1}}
      else
        {:error, %{"code" => "upstream_unavailable", "recovery" => "ambiguous"}}
      end
    end
  end

  setup do
    person = Ixway.AccountsFixtures.user_fixture(%{role: "member"})
    {:ok, key, _} = Keys.create_key(%{name: "banked-reset-demand"})
    now = System.system_time(:second)
    fixture = %{refresh: now + 1_800, parent: self(), outcome: :confirmed}
    Process.put(Provider, fixture)
    scope = Scope.for_user(person)
    attrs = CodexAccountFixture.attrs(Ecto.UUID.generate(), key.id, now + 3_600)
    {:ok, account} = Accounts.import(attrs, person.id)
    consent = %{"enabled" => "true", "lead_hours" => "1", "reserve" => "0"}
    {:ok, _} = Accounts.update_reset_policy(scope, account.id, %{}, consent)
    {:ok, account} = Accounts.sync(account.id, Provider)

    original = Application.get_env(:ixway, Gateway)

    backend = %{
      id: "codex-" <> account.id,
      codex_account_id: account.id,
      provider: :openai_codex,
      models: ["gpt-test"]
    }

    Application.put_env(:ixway, Gateway,
      backends: [backend],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Gateway, original)
      Registry.reload()
    end)

    demand = %{
      "key_id" => key.id,
      "key_version" => key.credential_version,
      "intent" => nil,
      "backend" => backend.id,
      "model" => "gpt-test",
      "weekly_reset_at" => fixture.refresh,
      "observed_at" => now,
      "revision" => account.revision
    }

    assert {:ok, %{codex_account_id: id}} = Registry.backend(backend.id)
    assert id == account.id
    assert {[{%{status: "active"}, true}], _} = Keys.load_projection([key.id], lock: false)
    stored = Repo.get!(Account, id)
    assert stored.reset_policy == %{"lead_hours" => 1, "reserve" => 0}

    assert ResetCredits.due_at(stored.quota, stored.reset_policy, now) ==
             fixture.refresh

    %{account: account, fixture: fixture, demand: demand, scope: scope}
  end

  test "confirms redemption, refreshes the allowance, and records why", ctx do
    id = ctx.account.id
    assert :ok = Accounts.redeem_reset(id, ctx.demand, Provider)
    assert_received {:consumed, "banked-credit", request}
    assert {:ok, _} = Ecto.UUID.cast(request)

    assert %Account{
             quota: %{"allowed" => true},
             reset_attempt: %{"outcome" => "reset"}
           } = Repo.get!(Account, id)

    assert %Event{details: %{"reason" => "weekly_allowance_exhausted", "outcome" => "reset"}} =
             Repo.get_by!(Event, account_id: id, action: "banked_reset_finished")

    assert :ok = Accounts.redeem_reset(id, ctx.demand, Provider)
    refute_received {:consumed, _, _}
  end

  test "a revoked opt-in fences older demand", ctx do
    id = ctx.account.id
    before = %{"lead_hours" => 1, "reserve" => 0}
    assert {:ok, _} = Accounts.update_reset_policy(ctx.scope, id, before, %{"enabled" => "false"})

    assert :ok = Accounts.redeem_reset(id, ctx.demand, Provider)
    refute_received {:consumed, _, _}
    assert Repo.get!(Account, id).reset_attempt == %{}
  end

  test "concurrent demand and an ambiguous response consume at most one reset", ctx do
    fixture = %{ctx.fixture | outcome: :ambiguous}
    id = ctx.account.id

    for _ <- 1..2 do
      Task.async(fn ->
        Process.put(Provider, fixture)
        Accounts.redeem_reset(id, ctx.demand, Provider)
      end)
    end
    |> Enum.each(&Task.await/1)

    assert_received {:consumed, "banked-credit", request}
    refute_received {:consumed, _, _}

    assert %Account{
             quota: %{"allowed" => false},
             reset_attempt: %{"request_id" => ^request, "outcome" => "unconfirmed"}
           } = Repo.get!(Account, id)

    Process.put(Provider, fixture)
    assert :ok = Accounts.redeem_reset(id, ctx.demand, Provider)
    refute_received {:consumed, _, _}
  end
end
