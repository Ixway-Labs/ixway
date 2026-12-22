defmodule Ixway.Accounts.AdmissionReplacementTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Execution}
  alias Ixway.Accounts.{AccessGrant, Admission, Invitation, Scope, User, UserToken}

  setup do
    owner = user_fixture(%{role: "owner"})

    {:ok, project} =
      Execution.create_project(%{
        slug: "admission-replacement-#{System.unique_integer([:positive])}",
        name: "Replacement admission"
      })

    %{owner: owner, scope: Scope.for_user(owner), project: project}
  end

  test "a replacement invitation rebinds a pending recipient and requires fresh email verification",
       %{
         scope: scope,
         project: project
       } do
    for withdrawn <- [:revoked, :expired] do
      email = unique_user_email()
      {:ok, {previous, first}} = Access.invite(scope, %{email: email})
      {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: first})
      {old_magic, _} = generate_user_magic_link_token(pending)

      if withdrawn == :revoked,
        do: assert({:ok, _} = Admission.revoke_invitation(scope, previous.id)),
        else:
          Repo.update!(
            Ecto.Changeset.change(previous,
              expires_at: DateTime.add(DateTime.utc_now(:second), -1)
            )
          )

      {:ok, {replacement, token}} =
        Access.invite(scope, %{
          email: email,
          project_id: project.id,
          role: "analyst",
          content_read: true
        })

      assert {:ok, renewed} =
               Accounts.register_user(%{
                 email: String.upcase(email),
                 invitation_token: token,
                 role: "owner",
                 status: "active"
               })

      assert renewed.id == pending.id
      assert renewed.status == "pending" and renewed.role == "member"
      assert renewed.invitation_id == replacement.id
      assert renewed.access_version == pending.access_version + 1
      refute Access.scope(renewed)
      refute Repo.get_by(AccessGrant, user_id: renewed.id)
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(old_magic)

      fresh = extract_user_token(&Accounts.deliver_login_instructions(renewed, &1))

      assert {:ok, {%User{status: "active"} = admitted, _}} =
               Accounts.login_user_by_magic_link(fresh, :accept)

      assert admitted.id == pending.id

      assert Repo.get_by!(AccessGrant, user_id: admitted.id, project_id: project.id).role ==
               "analyst"

      assert Repo.get!(Invitation, replacement.id).accepted_at
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(fresh, :accept)
    end
  end

  test "migrated confirmed password accounts with no invitation can be readmitted without losing their password",
       %{
         scope: scope,
         project: project
       } do
    existing = user_fixture(%{role: "member"}) |> set_password()
    old_session = Repo.get!(UserToken, existing.auth_session_id).token
    pending = Repo.update!(Ecto.Changeset.change(existing, status: "pending", invitation_id: nil))
    {old_magic, _} = generate_user_magic_link_token(pending)

    {:ok, {invitation, token}} =
      Access.invite(scope, %{email: pending.email, project_id: project.id, role: "member"})

    assert {:ok, rebound} =
             Accounts.register_user(%{email: pending.email, invitation_token: token})

    assert rebound.id == pending.id and rebound.status == "pending"
    assert rebound.hashed_password == pending.hashed_password
    refute Accounts.get_user_by_session_token(old_session)
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(old_magic)
    fresh = extract_user_token(&Accounts.deliver_login_instructions(rebound, &1))
    assert {:ok, preview} = Accounts.magic_link_login_preview(fresh)
    assert preview.id == pending.id and preview.status == "pending"
    assert preview.confirmed_at == existing.confirmed_at
    assert preview.hashed_password == existing.hashed_password
    refute Repo.get!(Invitation, invitation.id).accepted_at
    assert {:ok, {admitted, _}} = Accounts.login_user_by_magic_link(fresh, :accept)
    assert admitted.confirmed_at == existing.confirmed_at
    assert admitted.hashed_password == existing.hashed_password
    assert Accounts.get_user_by_email_and_password(existing.email, valid_user_password())
    assert Repo.get!(Invitation, invitation.id).accepted_at
  end

  test "replacement registration never reactivates active suspended or closed recipients", %{
    scope: scope
  } do
    for status <- ~w(active suspended closed) do
      user = user_fixture(%{role: "member", status: "active"})
      user = Repo.update!(Ecto.Changeset.change(user, status: status))
      {:ok, {invitation, token}} = Access.invite(scope, %{email: user.email})

      assert {:error, :invitation_required} =
               Accounts.register_user(%{email: user.email, invitation_token: token})

      assert Repo.get!(User, user.id).status == status
      assert is_nil(Repo.get!(Invitation, invitation.id).accepted_at)
    end
  end

  test "replacement email verification cannot preserve an unconfirmed preseeded password", %{
    scope: scope
  } do
    existing = user_fixture(%{role: "member"}) |> set_password()

    pending =
      Repo.update!(
        Ecto.Changeset.change(existing,
          status: "pending",
          confirmed_at: nil,
          invitation_id: nil
        )
      )

    {:ok, {invitation, token}} = Access.invite(scope, %{email: pending.email})

    assert {:ok, rebound} =
             Accounts.register_user(%{email: pending.email, invitation_token: token})

    fresh = extract_user_token(&Accounts.deliver_login_instructions(rebound, &1))

    assert {:error, :credential_recovery_required} =
             Accounts.login_user_by_magic_link(fresh, :accept)

    assert Repo.get!(User, pending.id).status == "pending"
    assert Repo.get!(User, pending.id).hashed_password == pending.hashed_password
    refute Accounts.get_user_by_email_and_password(pending.email, valid_user_password())
    assert is_nil(Repo.get!(Invitation, invitation.id).accepted_at)
  end

  test "replacement still checks recipient inviter revocation and single-use invitation state", %{
    scope: scope,
    owner: owner
  } do
    email = unique_user_email()
    {:ok, {old, token}} = Access.invite(scope, %{email: email})
    {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: token})
    {:ok, _} = Admission.revoke_invitation(scope, old.id)
    {:ok, {replacement, token}} = Access.invite(scope, %{email: email})

    assert {:error, :invitation_required} =
             Accounts.register_user(%{email: unique_user_email(), invitation_token: token})

    assert {:ok, rebound} = Accounts.register_user(%{email: email, invitation_token: token})
    fresh = extract_user_token(&Accounts.deliver_login_instructions(rebound, &1))
    Repo.update!(Ecto.Changeset.change(owner, status: "suspended"))
    assert {:error, :forbidden} = Accounts.login_user_by_magic_link(fresh, :accept)
    assert Repo.get!(User, pending.id).status == "pending"
    assert is_nil(Repo.get!(Invitation, replacement.id).accepted_at)
    refute Repo.get_by(AccessGrant, user_id: pending.id)
  end

  test "repeating a pending registration does not consume its invitation or invalidate its current email proof",
       %{
         scope: scope
       } do
    email = unique_user_email()
    {:ok, {invitation, token}} = Access.invite(scope, %{email: email})
    {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: token})
    {magic, _} = generate_user_magic_link_token(pending)
    assert {:ok, duplicate} = Accounts.register_user(%{email: email, invitation_token: token})
    assert duplicate.id == pending.id
    assert is_nil(Repo.get!(Invitation, invitation.id).accepted_at)
    assert {:ok, {%User{status: "active"}, _}} = Accounts.login_user_by_magic_link(magic, :accept)

    assert {:error, :invitation_required} =
             Accounts.register_user(%{email: email, invitation_token: token})
  end
end
