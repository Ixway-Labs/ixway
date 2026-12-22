defmodule Ixway.Accounts.MagicLinkPreviewTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Execution}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, Admission, Invitation, Scope, User, UserToken}

  setup do
    owner = user_fixture(%{role: "owner"})

    {:ok, project} =
      Execution.create_project(%{
        slug: "magic-preview-#{System.unique_integer([:positive])}",
        name: "Magic preview"
      })

    %{owner: owner, scope: Scope.for_user(owner), project: project}
  end

  test "a verified pending account without an invitation gets admission guidance without activation" do
    for confirmed <- [nil, DateTime.utc_now(:second)] do
      pending = unconfirmed_user_fixture(%{status: "pending", role: "member"})
      pending = Repo.update!(Ecto.Changeset.change(pending, confirmed_at: confirmed))
      token = extract_user_token(&Accounts.deliver_login_instructions(pending, &1))
      assert Accounts.get_user_by_magic_link_token(token).id == pending.id
      assert {:error, :admission_required} = Accounts.magic_link_login_preview(token)
      assert {:error, :invitation_required} = Accounts.login_user_by_magic_link(token)
      assert Repo.get!(User, pending.id).status == "pending"
      assert Repo.get!(User, pending.id).confirmed_at == confirmed
      refute Access.scope(pending)
      assert Accounts.get_user_by_magic_link_token(token).id == pending.id
    end
  end

  test "an invitation decision cannot consume an ordinary sign-in link", %{owner: user} do
    token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
    assert {:error, :invalid_invitation} = Accounts.login_user_by_magic_link(token, :accept)
    assert {:error, :invalid_invitation} = Accounts.login_user_by_magic_link(token, :decline)
    assert {:ok, {signed_in, _}} = Accounts.login_user_by_magic_link(token)
    assert signed_in.id == user.id
  end

  test "a valid recipient invitation preview is nonmutating and eventual admission is single use",
       ctx do
    {pending, invitation, token} = pending_link(ctx)
    user_before = Repo.get!(User, pending.id)
    tokens_before = Repo.aggregate(UserToken, :count)
    audits_before = Repo.aggregate(AccessAudit, :count)

    for _ <- 1..2 do
      assert {:ok, preview} = Accounts.magic_link_login_preview(token)
      assert preview.id == pending.id and preview.status == "pending"
    end

    assert Repo.get!(User, pending.id) == user_before
    assert Repo.aggregate(UserToken, :count) == tokens_before
    assert Repo.aggregate(AccessAudit, :count) == audits_before
    assert is_nil(Repo.get!(Invitation, invitation.id).accepted_at)
    refute Repo.get_by(AccessGrant, user_id: pending.id)

    assert {:error, :invitation_required} = Accounts.login_user_by_magic_link(token)
    assert {:ok, {active, _}} = Accounts.login_user_by_magic_link(token, :accept)
    assert active.id == pending.id and active.status == "active"

    assert Repo.get_by!(AccessGrant, user_id: active.id, project_id: ctx.project.id).role ==
             "analyst"

    assert {:error, :not_found} = Accounts.magic_link_login_preview(token)
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
  end

  for withdrawal <- [
        :revoked,
        :expired,
        :recipient_changed,
        :inviter_suspended,
        :inviter_demoted,
        :project_disabled
      ] do
    @withdrawal withdrawal
    test "preview and locked submission reject current #{@withdrawal} invitation policy", ctx do
      {pending, invitation, token} = pending_link(ctx)
      assert {:ok, _} = Accounts.magic_link_login_preview(token)
      withdraw(ctx, invitation, @withdrawal)
      assert {:error, :admission_required} = Accounts.magic_link_login_preview(token)
      assert {:error, _} = Accounts.login_user_by_magic_link(token, :accept)
      assert Repo.get!(User, pending.id).status == "pending"
      assert is_nil(Repo.get!(Invitation, invitation.id).accepted_at)
      refute Repo.get_by(AccessGrant, user_id: pending.id)
      assert Accounts.get_user_by_magic_link_token(token).id == pending.id
    end
  end

  test "an inviter's withdrawn disclosure ceiling makes a previously valid preview inadmissible",
       ctx do
    admin = Repo.update!(Ecto.Changeset.change(ctx.owner, role: "project_admin"))

    grant =
      Repo.insert!(%AccessGrant{
        user_id: admin.id,
        project_id: ctx.project.id,
        role: "project_admin",
        content_read: true
      })

    {pending, _invitation, token} = pending_link(%{ctx | scope: Scope.for_user(admin)})
    assert {:ok, _} = Accounts.magic_link_login_preview(token)
    Repo.update!(Ecto.Changeset.change(grant, content_read: false))
    assert {:error, :admission_required} = Accounts.magic_link_login_preview(token)
    assert {:error, :forbidden} = Accounts.login_user_by_magic_link(token, :accept)
    assert Repo.get!(User, pending.id).status == "pending"
  end

  test "suspended and closed verified links deny neutrally without consuming their proof" do
    for status <- ~w(suspended closed) do
      user = user_fixture(%{role: "member"})
      {token, _} = generate_user_magic_link_token(user)
      Repo.update!(Ecto.Changeset.change(user, status: status))
      assert {:error, :not_found} = Accounts.magic_link_login_preview(token)
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
      assert Accounts.get_user_by_magic_link_token(token).id == user.id
    end
  end

  test "an unconfirmed preseeded password requires credential recovery for active or pending accounts" do
    for status <- ~w(active pending) do
      user = unconfirmed_user_fixture(%{role: "member", status: status})
      user = Repo.update!(Ecto.Changeset.change(user, hashed_password: "preexisting hash"))
      {token, _} = generate_user_magic_link_token(user)
      assert {:error, :credential_recovery_required} = Accounts.magic_link_login_preview(token)
      assert {:error, :credential_recovery_required} = Accounts.login_user_by_magic_link(token)
      assert Repo.get!(User, user.id).status == status
      refute Repo.get!(User, user.id).confirmed_at
      assert Repo.get!(User, user.id).hashed_password == "preexisting hash"
    end
  end

  test "unknown expired and consumed links never reveal an admission result" do
    assert {:error, :not_found} = Accounts.magic_link_login_preview("invalid")
    user = unconfirmed_user_fixture(%{status: "pending", role: "member"})
    {token, hash} = generate_user_magic_link_token(user)
    offset_user_token(hash, -901, :second)
    assert {:error, :not_found} = Accounts.magic_link_login_preview(token)
    Repo.delete_all(from t in UserToken, where: t.token == ^hash)
    assert {:error, :not_found} = Accounts.magic_link_login_preview(token)
  end

  defp pending_link(ctx) do
    email = unique_user_email()

    {:ok, {invitation, invite}} =
      Access.invite(ctx.scope, %{
        email: email,
        project_id: ctx.project.id,
        role: "analyst",
        content_read: true
      })

    {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: invite})
    token = extract_user_token(&Accounts.deliver_login_instructions(pending, &1))
    {pending, invitation, token}
  end

  defp withdraw(ctx, invitation, :revoked),
    do: Admission.revoke_invitation(ctx.scope, invitation.id)

  defp withdraw(_ctx, invitation, :expired),
    do:
      Repo.update!(
        Ecto.Changeset.change(invitation, expires_at: DateTime.add(DateTime.utc_now(:second), -1))
      )

  defp withdraw(_ctx, invitation, :recipient_changed),
    do: Repo.update!(Ecto.Changeset.change(invitation, email: unique_user_email()))

  defp withdraw(ctx, _invitation, :inviter_suspended),
    do: Repo.update!(Ecto.Changeset.change(ctx.owner, status: "suspended"))

  defp withdraw(ctx, _invitation, :inviter_demoted),
    do: Repo.update!(Ecto.Changeset.change(ctx.owner, role: "member"))

  defp withdraw(ctx, _invitation, :project_disabled),
    do: Repo.update!(Ecto.Changeset.change(ctx.project, status: "disabled"))
end
