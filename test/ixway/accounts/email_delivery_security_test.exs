defmodule Ixway.Accounts.EmailDeliverySecurityTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Accounts
  alias Ixway.Accounts.{AuthAttempts, Scope, User, UserToken}

  setup do
    Swoosh.TestAssertions.set_swoosh_global()
    previous = Application.fetch_env!(:ixway, Ixway.Mailer)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Mailer, previous) end)
    user = unconfirmed_user_fixture(%{role: "member"}) |> authenticated_fixture()
    %{user: user}
  end

  test "login and email-change mail share a per-account allowance even as recipients change", %{
    user: user
  } do
    for _ <- 1..3, do: assert({:ok, _} = Accounts.deliver_login_instructions(user, & &1))
    for _ <- 1..2, do: assert({:ok, _} = change_email(user, unique_user_email()))
    assert {:error, :unavailable} = change_email(user, unique_user_email())
    assert {:error, :unavailable} = Accounts.deliver_login_instructions(user, & &1)

    for _ <- 1..5, do: assert_receive({:email, _})
    refute_receive {:email, _}

    # Three login links stay valid (anonymous resends do not revoke); only the
    # authenticated email-change proof is single-outstanding.
    assert Repo.aggregate(mail_tokens(user.id), :count) == 4
  end

  test "recipient delivery allowance is shared across accounts and both mail purposes", %{
    user: user
  } do
    recipient = unique_user_email()

    tokens =
      for _ <- 1..3, do: extract_user_token(fn fun -> change_email(user, recipient, [], fun) end)

    other = unconfirmed_user_fixture(%{role: "member"}) |> authenticated_fixture()
    for _ <- 1..2, do: assert({:ok, _} = change_email(other, recipient))
    assert {:error, :unavailable} = change_email(other, String.upcase(recipient))
    assert {:ok, changed} = Accounts.update_user_email(user, List.last(tokens))
    assert {:error, :unavailable} = Accounts.deliver_login_instructions(changed, & &1)
    assert {:ok, _} = change_email(other, unique_user_email())
  end

  test "login and change delivery share a source budget without trusting recipient rotation", %{
    user: user
  } do
    source = {192, 0, 2, 44}
    for _ <- 1..59, do: assert(AuthAttempts.allow?(:source, {:mail, source}))
    assert {:ok, _} = Accounts.deliver_login_instructions(user, & &1, source: source)
    assert {:error, :unavailable} = change_email(user, unique_user_email(), source: source)
    assert Repo.aggregate(mail_tokens(user.id), :count) == 1
    assert {:ok, _} = change_email(user, unique_user_email(), source: {192, 0, 2, 45})
  end

  test "failed and raised deliveries remove their new token and preserve a previously delivered login link",
       %{user: user} do
    first = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
    Application.put_env(:ixway, Ixway.Mailer, adapter: Ixway.FailingMailAdapter)
    assert {:error, :delivery_failed} = Accounts.deliver_login_instructions(user, & &1)

    assert {:error, :delivery_failed} =
             Accounts.deliver_login_instructions(user, fn _ -> raise "adapter boundary" end)

    assert Repo.aggregate(mail_tokens(user.id), :count) == 1
    assert Accounts.get_user_by_magic_link_token(first)
    Application.put_env(:ixway, Ixway.Mailer, adapter: Swoosh.Adapters.Test)
    assert {:ok, _} = Accounts.deliver_login_instructions(user, & &1)
    # Login links can be requested anonymously, so a new one does not revoke
    # the owner's earlier unexpired link.
    assert Accounts.get_user_by_magic_link_token(first)
    assert Repo.aggregate(mail_tokens(user.id), :count) == 2
  end

  test "expired login and change proofs release slots without deleting sessions or MFA enrollments",
       %{user: user} do
    for {context, age} <- [{"login", -901}, {"change:#{user.email}", -8 * 86_400}],
        _ <- 1..6 do
      {_encoded, token} = UserToken.build_email_token(user, context)
      Repo.insert!(%{token | inserted_at: DateTime.add(DateTime.utc_now(:second), age)})
    end

    {_previous, row} = UserToken.build_email_token(user, "change:#{user.email}")
    previous = Repo.insert!(row)

    enrollment =
      Repo.insert!(%UserToken{user_id: user.id, context: "totp_enrollment", token: <<1>>})

    assert {:ok, _} = Accounts.deliver_login_instructions(user, & &1)
    assert Repo.aggregate(mail_tokens(user.id), :count) == 2
    assert Repo.get(UserToken, previous.id)
    assert Repo.get(UserToken, enrollment.id)
    assert Repo.get(UserToken, user.auth_session_id)
  end

  test "legacy excess unexpired proofs refuse issuance while retaining every earlier capability",
       %{user: user} do
    earlier =
      for _ <- 1..6 do
        {_encoded, token} = UserToken.build_email_token(user, "change:#{user.email}")
        Repo.insert!(token)
      end

    assert {:error, :unavailable} = Accounts.deliver_login_instructions(user, & &1)
    assert {:error, :unavailable} = change_email(user, unique_user_email())
    assert Repo.aggregate(mail_tokens(user.id), :count) == 6
    for row <- earlier, do: assert(Repo.get(UserToken, row.id))
    refute_receive {:email, _}

    for row <- earlier, do: Repo.delete!(row)
    assert {:ok, _} = Accounts.deliver_login_instructions(user, & &1)
    assert Repo.aggregate(mail_tokens(user.id), :count) == 1
  end

  test "email-change issuance and finalization require current persisted authentication within two hours",
       %{user: user} do
    email = unique_user_email()
    token = extract_user_token(fn fun -> change_email(user, email, [], fun) end)
    assert_receive {:email, %{subject: "Update email instructions"}}
    stale = DateTime.add(DateTime.utc_now(:second), -7201)

    Repo.update_all(from(t in UserToken, where: t.id == ^user.auth_session_id),
      set: [authenticated_at: stale]
    )

    forged = %{user | authenticated_at: DateTime.utc_now(:second)}
    refute Accounts.recent_authentication?(forged)
    assert {:error, :reauthenticate} = change_email(forged, unique_user_email())
    assert {:error, :transaction_aborted} = Accounts.update_user_email(forged, token)

    assert {:error, :reauthenticate} =
             Accounts.update_user_password(forged, %{password: "new valid password"})

    assert Repo.get!(User, user.id).email == user.email
    assert Repo.aggregate(mail_tokens(user.id), :count) == 1
    refute_receive {:email, %{subject: "Update email instructions"}}, 20
  end

  test "recent persisted magic-link primary supports ordinary account settings without privileged assurance",
       %{user: user} do
    session = Repo.get!(UserToken, user.auth_session_id)

    Repo.update!(
      Ecto.Changeset.change(session, authenticated_method: "magic_link", mfa_verified_at: nil)
    )

    {user, _} = Accounts.get_user_by_session_token(session.token)
    assert Accounts.recent_authentication?(user)
    refute Ixway.Access.assured?(Scope.for_user(user))
    email = unique_user_email()
    token = extract_user_token(fn fun -> change_email(user, email, [], fun) end)
    assert {:ok, changed} = Accounts.update_user_email(user, token)
    assert changed.email == email

    assert {:ok, {_, _}} =
             Accounts.update_user_password(changed, %{password: "new valid password"})
  end

  test "no external mail is sent inside an unmanaged transaction", %{user: user} do
    assert {:error, :refused} =
             Repo.transact(fn ->
               assert {:error, :unavailable} = change_email(user, unique_user_email())
               assert {:error, :unavailable} = Accounts.deliver_login_instructions(user, & &1)
               {:error, :refused}
             end)

    refute_receive {:email, _}
    assert Repo.aggregate(mail_tokens(user.id), :count) == 0
  end

  test "password notices have no proof or action link and are suppressed on rollback", %{
    user: user
  } do
    assert {:error, :discard} =
             Repo.transact(fn ->
               assert {:ok, _} =
                        Accounts.update_user_password(user, %{password: "private password one"})

               {:error, :discard}
             end)

    refute_receive {:email, %{subject: "Your Ixway password changed"}}
    assert {:ok, _} = Accounts.update_user_password(user, %{password: "private password two"})

    assert_receive {:email,
                    %{
                      subject: "Your Ixway password changed",
                      to: [{"", address}],
                      text_body: body
                    }}

    assert address == user.email
    refute body =~ "private password"
    refute body =~ "http"
    assert Repo.aggregate(mail_tokens(user.id), :count) == 0
  end

  test "a refused password notice leaves a committed change and a secret-free audit failure", %{
    user: user
  } do
    Application.put_env(:ixway, Ixway.Mailer, adapter: Ixway.FailingMailAdapter)
    password = "private password three"
    assert {:ok, _} = Accounts.update_user_password(user, %{password: password})
    assert User.valid_password?(Repo.reload!(user), password)

    assert %Ixway.Accounts.AccessAudit{outcome: "failed", metadata: %{}} =
             Repo.get_by!(Ixway.Accounts.AccessAudit,
               resource_id: user.id,
               action: "password_notice"
             )

    refute_receive {:email, %{subject: "Your Ixway password changed"}}
  end

  test "the private operator mailbox keeps an outstanding login link ahead of an informational notice",
       %{user: user} do
    alias Ixway.Accounts.UserNotifier
    alias Ixway.Mailer.OperatorMailbox
    Application.put_env(:ixway, Ixway.Mailer, adapter: OperatorMailbox)

    assert {:ok, %{text_body: expected}} =
             Accounts.deliver_login_instructions(user, fn token -> "/users/log-in/#{token}" end)

    assert {:error, :delivery_failed} = UserNotifier.deliver_password_changed_notice(user.email)
    refute UserNotifier.invitation_delivery?()
    assert :manual = UserNotifier.deliver_invitation(user.email, "/private-invitation")
    assert {:ok, ^expected} = OperatorMailbox.take(user.email)
    assert :ok = UserNotifier.deliver_password_changed_notice(user.email)
    assert {:ok, notice} = OperatorMailbox.take(user.email)
    assert notice =~ "password was updated"
    refute notice =~ "/users/log-in/"
  end

  defp change_email(user, email, opts \\ [], fun \\ & &1),
    do:
      Accounts.deliver_user_update_email_instructions(
        %{user | email: email},
        user.email,
        fun,
        opts
      )

  defp mail_tokens(user_id),
    do:
      from(t in UserToken,
        where: t.user_id == ^user_id and (t.context == "login" or like(t.context, "change:%"))
      )
end
