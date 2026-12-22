defmodule Ixway.Accounts.SelfDeactivationTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Accounts}
  alias Ixway.Accounts.{AccessAudit, Scope, User, UserToken}

  setup do
    owner = user_fixture(%{role: "owner"})
    other = user_fixture(%{role: "owner"})

    %{
      owner: owner,
      scope: Scope.for_user(owner),
      other: other,
      other_scope: Scope.for_user(other)
    }
  end

  for status <- ~w(pending suspended closed), keys <- [:atoms, :strings] do
    @status status
    @keys keys
    test "self #{@status} with #{@keys} params is denied even with another active owner", ctx do
      before = Repo.get!(User, ctx.owner.id)
      sessions = tokens(ctx.owner.id)
      allowed = allowed_audits()
      attrs = if @keys == :atoms, do: %{status: @status}, else: %{"status" => @status}

      assert Access.allowed?(ctx.scope, :access_manage)

      assert Repo.aggregate(
               from(u in User, where: u.role == "owner" and u.status == "active"),
               :count
             ) >= 2

      assert {:error, :self_deactivation} =
               Access.update_user(ctx.scope, ctx.owner.id, attrs, ctx.owner.access_version)

      assert Repo.get!(User, ctx.owner.id) == before
      assert tokens(ctx.owner.id) == sessions
      assert allowed_audits() == allowed
      assert Access.allowed?(ctx.scope, :access_manage)
      assert_self_denial(ctx.owner)
    end
  end

  test "atom and empty status values cannot bypass the human self-deactivation guard", ctx do
    before = Repo.get!(User, ctx.owner.id)
    sessions = tokens(ctx.owner.id)

    for status <- [:pending, :suspended, :closed, nil, ""] do
      assert {:error, :self_deactivation} =
               Access.update_user(
                 ctx.scope,
                 ctx.owner.id,
                 %{status: status},
                 before.access_version
               )

      assert Repo.get!(User, ctx.owner.id) == before
      assert tokens(ctx.owner.id) == sessions
    end

    assert_self_denial(ctx.owner)
  end

  test "forged actor IDs cannot disguise the actual current human account", ctx do
    before = Repo.get!(User, ctx.owner.id)
    sessions = tokens(ctx.owner.id)

    for actor_id <- [ctx.other.id, Ecto.UUID.generate(), nil] do
      forged = %{ctx.scope | actor_id: actor_id}

      assert {:error, :self_deactivation} =
               Access.update_user(
                 forged,
                 ctx.owner.id,
                 %{status: "suspended"},
                 before.access_version
               )

      assert Repo.get!(User, ctx.owner.id) == before
      assert tokens(ctx.owner.id) == sessions
    end

    assert_self_denial(ctx.owner)

    refute Repo.exists?(
             from a in AccessAudit,
               where: a.action == "access_change" and a.actor_id == ^ctx.other.id
           )
  end

  test "self protection preserves target revision and current session checks", ctx do
    assert {:error, :stale_version} =
             Access.update_user(
               ctx.scope,
               ctx.owner.id,
               %{status: "suspended"},
               ctx.owner.access_version + 1
             )

    Repo.delete!(Repo.get!(UserToken, ctx.scope.auth_session_id))

    assert {:error, :forbidden} =
             Access.update_user(
               ctx.scope,
               ctx.owner.id,
               %{status: "suspended"},
               ctx.owner.access_version
             )

    assert Repo.get!(User, ctx.owner.id).status == "active"
    assert Repo.get!(User, ctx.owner.id).access_version == ctx.owner.access_version
  end

  for status <- ~w(pending suspended closed) do
    @status status
    test "another freshly authorized owner can change the target to #{@status} and revoke its sessions",
         ctx do
      other_sessions = tokens(ctx.other.id)
      target_token = Accounts.generate_user_session_token(ctx.owner)

      assert {:ok, updated} =
               Access.update_user(
                 ctx.other_scope,
                 ctx.owner.id,
                 %{status: @status},
                 ctx.owner.access_version
               )

      assert updated.status == @status
      assert updated.access_version == ctx.owner.access_version + 1
      assert tokens(ctx.owner.id) == []
      refute Accounts.get_user_by_session_token(target_token)
      assert tokens(ctx.other.id) == other_sessions
      assert Access.allowed?(ctx.other_scope, :access_manage)

      assert Repo.exists?(
               from a in AccessAudit,
                 where:
                   a.action == "access_update" and a.outcome == "allowed" and
                     a.actor_id == ^ctx.other.id and a.resource_id == ^ctx.owner.id
             )
    end
  end

  test "trusted deployment offboarding and audited owner recovery retain their existing authority",
       ctx do
    before = Repo.get!(User, ctx.owner.id)

    assert {:ok, suspended} =
             Access.update_user(
               Access.deployment_operator(),
               before.id,
               %{status: "suspended"},
               before.access_version
             )

    assert suspended.status == "suspended"
    assert tokens(before.id) == []

    assert {:ok, recovered} =
             Access.recover_owner(before.email, "Reviewed deployment account recovery")

    assert recovered.id == before.id and recovered.role == "owner" and
             recovered.status == "active"

    assert recovered.access_version == before.access_version + 2
    assert recovered.hashed_password == before.hashed_password
    assert recovered.totp_secret == before.totp_secret
    assert tokens(before.id) == []
    assert Repo.get!(User, ctx.other.id).status == "active"
  end

  test "an explicit active self-update and ordinary role change still follow the existing owner rules",
       ctx do
    assert {:ok, updated} =
             Access.update_user(
               ctx.scope,
               ctx.owner.id,
               %{status: "active", self_content: true},
               ctx.owner.access_version
             )

    assert updated.self_content and updated.status == "active"

    assert {:ok, demoted} =
             Access.update_user(
               ctx.scope,
               ctx.owner.id,
               %{role: "operator"},
               updated.access_version
             )

    assert demoted.role == "operator" and demoted.status == "active"
    assert Repo.get!(User, ctx.other.id).role == "owner"
  end

  defp tokens(id), do: Repo.all(from t in UserToken, where: t.user_id == ^id, order_by: t.id)

  defp allowed_audits,
    do: Repo.all(from a in AccessAudit, where: a.outcome == "allowed", order_by: a.id)

  defp assert_self_denial(owner) do
    rows =
      Repo.all(
        from a in AccessAudit,
          where: a.actor_id == ^owner.id and a.action == "access_change" and a.outcome == "denied"
      )

    assert rows != []

    assert Enum.all?(
             rows,
             &(&1.metadata == %{
                 "reason" => "self_deactivation",
                 "version" => owner.access_version
               })
           )
  end
end
