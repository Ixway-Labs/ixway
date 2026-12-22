defmodule Ixway.Codex.ContributionsTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Commands}
  alias Ixway.Accounts.Scope
  alias Ixway.Codex.{Account, Accounts, Event}
  alias Ixway.CodexAccountFixture
  alias Ixway.Gateway.CodexAccounts, as: Cache

  setup do
    owner = user_fixture(%{role: "owner"})
    person = user_fixture(%{role: "member"})
    other = user_fixture(%{role: "member"})

    attrs =
      CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        System.system_time(:second) + 3600
      )

    %{owner: owner, person: person, other: other, attrs: attrs}
  end

  test "custody is explicit, validated and immutable across credential replacement", ctx do
    attrs = Map.put(ctx.attrs, "contributor_user_id", ctx.person.id)
    assert {:ok, account} = Accounts.import(attrs, ctx.owner.id)
    assert account.contributor_user_id == ctx.person.id
    assert [own] = Accounts.contributions(Scope.for_user(ctx.person))

    assert Map.keys(own) |> Enum.sort() == [
             :id,
             :label,
             :reset_allowance,
             :reset_policy,
             :revision,
             :state,
             :withdrawn_at
           ]

    assert Accounts.contributions(Scope.for_user(ctx.other)) == []
    assert Accounts.contributions(Access.deployment_operator()) == []
    assert Accounts.contributions(nil) == []

    assert {:ok, replaced} =
             Accounts.reimport(account.id, Map.put(attrs, "contributor_user_id", ctx.other.id))

    assert replaced.contributor_user_id == ctx.person.id

    assert {:ok, legacy} =
             Accounts.import(
               Map.update!(
                 ctx.attrs,
                 "credentials",
                 &put_in(&1, ["tokens", "access_token"], token(Ecto.UUID.generate()))
               )
             )

    assert legacy.contributor_user_id == nil

    assert {:error, :invalid_contributor} =
             Accounts.import(Map.put(ctx.attrs, "contributor_user_id", "bad"))

    assert {:error, :invalid_contributor} =
             Accounts.import(Map.put(ctx.attrs, "contributor_user_id", Ecto.UUID.generate()))
  end

  defmodule ResetReader do
    def usage(_, id) do
      {:ok, body} = Ixway.CodexAccountFixture.usage(nil, nil)

      {:ok,
       Map.merge(body, %{
         "account_id" => id,
         "rate_limit_reset_credits" => %{"available_count" => 1}
       })}
    end

    def reset_credits(_, _) do
      {:ok,
       %{
         "available_count" => 1,
         "credits" => [
           %{
             "id" => "private-reset-id",
             "status" => "available",
             "reset_type" => "codex_rate_limits",
             "expires_at" => DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
           }
         ]
       }}
    end
  end

  test "off-path synchronization shows only the contributor the normalized reset details", ctx do
    assert {:ok, account} = Accounts.import(ctx.attrs, ctx.person.id)
    assert {:ok, _} = Accounts.sync(account.id, ResetReader)

    assert [%{reset_allowance: %{banked: %{count: 1, details: [reset]}}}] =
             Accounts.contributions(Scope.for_user(ctx.person))

    assert reset["windows"] == ["five_hour", "weekly"]
    assert is_integer(reset["expires_at"])
    refute inspect(reset) =~ "private-reset-id"
    assert Accounts.contributions(Scope.for_user(ctx.other)) == []
  end

  test "only the contributor may grant and revoke consent independently of account policy", ctx do
    attrs = Map.put(ctx.attrs, "contributor_user_id", ctx.person.id)
    assert {:ok, account} = Accounts.import(attrs, ctx.owner.id)

    consent = %{"enabled" => "true", "lead_hours" => "6", "reserve" => "1"}
    policy = %{"lead_hours" => 6, "reserve" => 1}
    owner = Scope.for_user(ctx.owner)
    contributor = Scope.for_user(ctx.person)

    assert {:error, :not_found} = Accounts.update_reset_policy(owner, account.id, %{}, consent)
    assert {:ok, _} = Accounts.update_reset_policy(contributor, account.id, %{}, consent)
    assert [%{reset_policy: ^policy}] = Accounts.contributions(contributor)

    assert {:error, :stale_revision} =
             Accounts.update_reset_policy(contributor, account.id, %{}, %{"enabled" => "false"})

    assert {:ok, _} = Accounts.update_policy(account.id, attrs["policy"], ctx.owner.id)
    assert [%{reset_policy: ^policy}] = Accounts.contributions(contributor)

    assert {:ok, _} =
             Accounts.update_reset_policy(contributor, account.id, policy, %{"enabled" => "false"})

    assert [%{reset_policy: empty}] = Accounts.contributions(contributor)
    assert empty == %{}
  end

  test "human imports default to self and inactive contributors are rejected", ctx do
    assert {:ok, own} = Accounts.import(ctx.attrs, ctx.owner.id)
    assert own.contributor_user_id == ctx.owner.id

    assert {:ok, _} =
             Access.update_user(
               Scope.for_user(ctx.owner),
               ctx.person.id,
               %{status: "closed"},
               ctx.person.access_version
             )

    assert {:error, :invalid_contributor} =
             Accounts.import(Map.put(ctx.attrs, "contributor_user_id", ctx.person.id))
  end

  test "only the current contributor can withdraw; withdrawal clears ciphertext and cannot be revived",
       ctx do
    {:ok, a} = Accounts.import(Map.put(ctx.attrs, "contributor_user_id", ctx.person.id))
    scope = Scope.for_user(ctx.person)
    assert {:error, :not_found} = Accounts.withdraw(Scope.for_user(ctx.other), a.id, a.revision)
    assert {:error, :forbidden} = Accounts.withdraw(nil, a.id, a.revision)
    assert {:error, :not_found} = Accounts.withdraw(scope, "bad", a.revision)
    assert {:error, :stale_revision} = Accounts.withdraw(scope, a.id, a.revision + 1)
    assert {:ok, withdrawn} = Accounts.withdraw(scope, a.id, a.revision)
    assert withdrawn.state == "revoked"
    assert Repo.get!(Account, a.id).credentials == nil
    assert Cache.get(a.id).state == "revoked"
    assert {:error, :contribution_withdrawn} = Accounts.reimport(a.id, ctx.attrs)
    assert {:error, :contribution_withdrawn} = Accounts.reconnect(a.id, %{})
    assert Repo.get_by!(Event, account_id: a.id, action: "withdrawn").actor_id == ctx.person.id
  end

  test "suspension inventories and pauses contributions, fences synchronization and never auto-resumes",
       ctx do
    {:ok, a} = Accounts.import(Map.put(ctx.attrs, "contributor_user_id", ctx.person.id))

    {:ok, unowned} =
      Accounts.import(
        Map.update!(
          ctx.attrs,
          "credentials",
          &put_in(&1, ["tokens", "access_token"], token(Ecto.UUID.generate()))
        )
      )

    owner = Scope.for_user(ctx.owner)
    person_scope = Scope.for_user(ctx.person)
    assert {:ok, impact} = Access.offboarding_impact(owner, ctx.person.id)
    assert [%{id: id, label: _, state: "pending"}] = impact.subscriptions
    assert id == a.id

    assert {:ok, suspended} =
             Access.update_user(
               owner,
               ctx.person.id,
               %{status: "suspended"},
               ctx.person.access_version
             )

    paused = Repo.get!(Account, a.id)
    assert paused.state == "paused"
    assert paused.revision == a.revision + 1
    assert paused.claim == nil
    assert Cache.get(a.id).state == "paused"
    assert Repo.get!(Account, unowned.id).state == "pending"
    assert {:error, :inactive} = Accounts.sync(a.id)
    assert {:error, :contributor_inactive} = Accounts.transition(a.id, "resume")
    assert {:error, :contributor_inactive} = Accounts.reimport(a.id, ctx.attrs)
    assert {:error, :forbidden} = Accounts.withdraw(person_scope, a.id, paused.revision)

    assert {:ok, _} =
             Access.update_user(
               owner,
               ctx.person.id,
               %{status: "active"},
               suspended.access_version
             )

    assert Repo.get!(Account, a.id).state == "paused"
  end

  test "an enclosing rollback leaves durable state and published snapshot unchanged", ctx do
    {:ok, a} = Accounts.import(Map.put(ctx.attrs, "contributor_user_id", ctx.person.id))

    assert {:error, :denied} =
             Commands.run_committed(
               Scope.for_user(ctx.owner),
               fn _ -> true end,
               fn ->
                 assert {:ok, _} =
                          Access.update_user(
                            Scope.for_user(ctx.owner),
                            ctx.person.id,
                            %{status: "suspended"},
                            ctx.person.access_version
                          )

                 Repo.rollback(:cancelled)
               end,
               fn -> :denied end
             )

    assert Repo.get!(Account, a.id).state == "pending"
    assert Cache.get(a.id).state == "pending"
  end

  defp token(identity) do
    claims = %{
      "exp" => System.system_time(:second) + 3600,
      "https://api.openai.com/auth" => %{"chatgpt_account_id" => identity}
    }

    "synthetic." <> Base.url_encode64(Jason.encode!(claims), padding: false) <> ".sig"
  end
end
