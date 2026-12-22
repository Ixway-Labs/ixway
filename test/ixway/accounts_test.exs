defmodule Ixway.AccountsTest do
  use Ixway.DataCase, async: false

  alias Ixway.Accounts

  import Ixway.AccountsFixtures
  alias Ixway.Accounts.{Scope, User, UserToken}

  describe "get_user_by_email/1" do
    test "does not return the user if the email does not exist" do
      refute Accounts.get_user_by_email("unknown@example.com")
    end

    test "returns the user if the email exists" do
      %{id: id} = user = user_fixture()
      assert %User{id: ^id} = Accounts.get_user_by_email(user.email)
    end
  end

  describe "get_user_by_email_and_password/2" do
    test "does not return the user if the email does not exist" do
      refute Accounts.get_user_by_email_and_password("unknown@example.com", "hello world!")
    end

    test "does not return the user if the password is not valid" do
      user = user_fixture() |> set_password()
      refute Accounts.get_user_by_email_and_password(user.email, "invalid")
    end

    test "returns the user if the email and password are valid" do
      %{id: id} = user = user_fixture() |> set_password()

      assert %User{id: ^id} =
               Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    end
  end

  describe "get_user!/1" do
    test "raises if id is invalid" do
      assert_raise Ecto.NoResultsError, fn ->
        Accounts.get_user!("11111111-1111-1111-1111-111111111111")
      end
    end

    test "returns the user with the given id" do
      %{id: id} = user = user_fixture()
      assert %User{id: ^id} = Accounts.get_user!(user.id)
    end
  end

  describe "register_user/1" do
    test "requires email to be set" do
      {:error, changeset} = Accounts.register_user(%{})

      assert %{email: ["can't be blank"]} = errors_on(changeset)
    end

    test "validates email when given" do
      {:error, changeset} = Accounts.register_user(%{email: "not valid"})

      assert %{email: ["must have the @ sign and no spaces"]} = errors_on(changeset)
    end

    test "validates maximum values for email for security" do
      too_long = String.duplicate("db", 100)
      {:error, changeset} = Accounts.register_user(%{email: too_long})
      assert "should be at most 160 character(s)" in errors_on(changeset).email
    end

    test "does not reveal an existing account before verifying a valid invitation" do
      %{email: email} = user_fixture()
      assert {:error, :invitation_required} = Accounts.register_user(%{email: email})

      assert {:error, :invitation_required} =
               Accounts.register_user(%{email: String.upcase(email)})

      assert {:error, :invitation_required} =
               Accounts.register_user(%{email: unique_user_email()})
    end

    test "registers invited pending users without password" do
      email = unique_user_email()
      owner = user_fixture(%{role: "owner"})

      {:ok, {_, token}} =
        Ixway.Access.invite(Scope.for_user(owner), %{email: email})

      {:ok, user} =
        Accounts.register_user(valid_user_attributes(email: email, invitation_token: token))

      assert user.email == email
      assert is_nil(user.hashed_password)
      assert is_nil(user.confirmed_at)
      assert is_nil(user.password)
    end
  end

  describe "sudo_mode?/1" do
    test "validates the authenticated_at time" do
      now = DateTime.utc_now()

      assert Accounts.sudo_mode?(%User{authenticated_at: DateTime.utc_now()})
      assert Accounts.sudo_mode?(%User{authenticated_at: DateTime.add(now, -119, :minute)})
      refute Accounts.sudo_mode?(%User{authenticated_at: DateTime.add(now, -120, :minute)})
      refute Accounts.sudo_mode?(%User{authenticated_at: DateTime.add(now, 1, :minute)})

      # not authenticated
      refute Accounts.sudo_mode?(%User{})
    end
  end

  describe "change_user_email/3" do
    test "returns a user changeset" do
      assert %Ecto.Changeset{} = changeset = Accounts.change_user_email(%User{})
      assert changeset.required == [:email]
    end
  end

  describe "deliver_user_update_email_instructions/3" do
    setup do
      %{user: user_fixture()}
    end

    test "sends token through notification", %{user: user} do
      email = unique_user_email()

      token =
        extract_user_token(fn url ->
          Accounts.deliver_user_update_email_instructions(%{user | email: email}, user.email, url)
        end)

      {:ok, token} = Base.url_decode64(token, padding: false)
      assert user_token = Repo.get_by(UserToken, token: :crypto.hash(:sha256, token))
      assert user_token.user_id == user.id
      assert user_token.sent_to == email
      assert user_token.context == "change:#{user.email}"
    end
  end

  describe "update_user_email/2" do
    setup do
      user = unconfirmed_user_fixture() |> authenticated_fixture()
      email = unique_user_email()

      token =
        extract_user_token(fn url ->
          Accounts.deliver_user_update_email_instructions(%{user | email: email}, user.email, url)
        end)

      %{user: user, token: token, email: email}
    end

    test "updates the email with a valid token", %{user: user, token: token, email: email} do
      assert {:ok, %{email: ^email}} = Accounts.update_user_email(user, token)
      changed_user = Repo.get!(User, user.id)
      assert changed_user.email != user.email
      assert changed_user.email == email

      refute Repo.exists?(
               from t in UserToken, where: t.user_id == ^user.id and like(t.context, "change:%")
             )
    end

    test "does not update email with invalid token", %{user: user} do
      assert Accounts.update_user_email(user, "oops") ==
               {:error, :transaction_aborted}

      assert Repo.get!(User, user.id).email == user.email
      assert Repo.get_by(UserToken, user_id: user.id, context: "change:#{user.email}")
    end

    test "does not update email if user email changed", %{user: user, token: token} do
      assert Accounts.update_user_email(%{user | email: "current@example.com"}, token) ==
               {:error, :transaction_aborted}

      assert Repo.get!(User, user.id).email == user.email
      assert Repo.get_by(UserToken, user_id: user.id, context: "change:#{user.email}")
    end

    test "does not update email if token expired", %{user: user, token: token} do
      {1, nil} =
        Repo.update_all(from(t in UserToken, where: like(t.context, "change:%")),
          set: [inserted_at: ~N[2020-01-01 00:00:00]]
        )

      assert Accounts.update_user_email(user, token) ==
               {:error, :transaction_aborted}

      assert Repo.get!(User, user.id).email == user.email
      assert Repo.get_by(UserToken, user_id: user.id, context: "change:#{user.email}")
    end
  end

  describe "change_user_password/3" do
    test "returns a user changeset" do
      assert %Ecto.Changeset{} = changeset = Accounts.change_user_password(%User{})
      assert changeset.required == [:password]
    end

    test "allows fields to be set" do
      changeset =
        Accounts.change_user_password(
          %User{},
          %{
            "password" => "new valid password"
          },
          hash_password: false
        )

      assert changeset.valid?
      assert get_change(changeset, :password) == "new valid password"
      assert is_nil(get_change(changeset, :hashed_password))
    end
  end

  describe "update_user_password/2" do
    setup do
      %{user: user_fixture()}
    end

    test "validates password", %{user: user} do
      {:error, changeset} =
        Accounts.update_user_password(user, %{
          password: "not valid",
          password_confirmation: "another"
        })

      assert %{
               password: ["should be at least 12 character(s)"],
               password_confirmation: ["does not match password"]
             } = errors_on(changeset)
    end

    test "validates maximum values for password for security", %{user: user} do
      too_long = String.duplicate("db", 100)

      {:error, changeset} =
        Accounts.update_user_password(user, %{password: too_long})

      assert "should be at most 72 character(s)" in errors_on(changeset).password
    end

    test "updates the password", %{user: user} do
      {:ok, {user, expired_tokens}} =
        Accounts.update_user_password(user, %{
          password: "new valid password"
        })

      assert Enum.all?(expired_tokens, &(&1.user_id == user.id))
      assert is_nil(user.password)
      assert Accounts.get_user_by_email_and_password(user.email, "new valid password")
    end

    test "deletes all tokens for the given user", %{user: user} do
      _ = Accounts.generate_user_session_token(user)

      {:ok, {_, _}} =
        Accounts.update_user_password(user, %{
          password: "new valid password"
        })

      refute Repo.get_by(UserToken, user_id: user.id)
    end

    test "a revoked source session cannot change a password or consume an email-change token", %{
      user: user
    } do
      email = unique_user_email()

      email_token =
        extract_user_token(fn url ->
          Accounts.deliver_user_update_email_instructions(%{user | email: email}, user.email, url)
        end)

      Repo.delete_all(from t in UserToken, where: t.id == ^user.auth_session_id)

      assert {:error, :not_found} =
               Accounts.update_user_password(user, %{password: "new valid password"})

      assert {:error, :transaction_aborted} = Accounts.update_user_email(user, email_token)
      unchanged = Repo.get!(User, user.id)
      assert unchanged.email == user.email
      assert unchanged.hashed_password == user.hashed_password

      assert Repo.exists?(
               from t in UserToken,
                 where: t.user_id == ^user.id and t.context == ^"change:#{user.email}"
             )
    end
  end

  describe "current password re-entry" do
    setup do
      %{user: user_fixture() |> set_password()}
    end

    test "a password change needs the current password", %{user: user} do
      for attempt <- [%{}, %{current_password: "not the password"}] do
        assert {:error, changeset} =
                 Accounts.update_user_password(
                   user,
                   Map.put(attempt, :password, "a new password!")
                 )

        assert "is not valid" in errors_on(changeset).current_password
      end

      assert {:ok, {_user, _tokens}} =
               Accounts.update_user_password(user, %{
                 "current_password" => valid_user_password(),
                 "password" => "a new password!"
               })

      assert Accounts.get_user_by_email_and_password(user.email, "a new password!")
    end

    test "an email change needs the current password, and tells the previous address", %{
      user: user
    } do
      email = unique_user_email()
      changed = %{user | email: email}
      url = &"[TOKEN]#{&1}[TOKEN]"

      assert {:error, :current_password} =
               Accounts.deliver_user_update_email_instructions(changed, user.email, url)

      assert {:error, :current_password} =
               Accounts.deliver_user_update_email_instructions(changed, user.email, url,
                 current_password: "not the password"
               )

      token =
        extract_user_token(fn url ->
          Accounts.deliver_user_update_email_instructions(changed, user.email, url,
            current_password: valid_user_password()
          )
        end)

      assert {:ok, %{email: ^email}} = Accounts.update_user_email(user, token)

      previous = user.email

      assert_received {:email,
                       %Swoosh.Email{
                         to: [{_, ^previous}],
                         subject: "Your Ixway email address was changed"
                       } = notice}

      assert notice.text_body =~ email
    end

    test "an account without a password relies on its recent sign-in" do
      passwordless = user_fixture()
      assert is_nil(passwordless.hashed_password)
      assert Accounts.current_password?(passwordless, nil)

      assert {:ok, _} =
               Accounts.update_user_password(passwordless, %{password: "a first password"})
    end

    test "re-entry attempts are budgeted per account", %{user: user} do
      for _ <- 1..10, do: refute(Accounts.current_password?(user, "guess"))
      refute Accounts.current_password?(user, valid_user_password())
    end
  end

  describe "generate_user_session_token/1" do
    setup do
      %{user: user_fixture()}
    end

    test "generates a token", %{user: user} do
      token = Accounts.generate_user_session_token(user)
      assert user_token = Repo.get_by(UserToken, token: token)
      assert user_token.context == "session"
      assert user_token.authenticated_at != nil

      # Creating the same token for another user should fail
      assert_raise Ecto.ConstraintError, fn ->
        Repo.insert!(%UserToken{
          token: user_token.token,
          user_id: user_fixture().id,
          context: "session"
        })
      end
    end

    test "renewal preserves persisted primary authentication time despite supplied timestamps", %{
      user: user
    } do
      authenticated_at = DateTime.add(DateTime.utc_now(:second), -3600)

      Repo.update_all(from(t in UserToken, where: t.id == ^user.auth_session_id),
        set: [authenticated_at: authenticated_at]
      )

      user = %{user | authenticated_at: DateTime.utc_now(:second)}
      token = Accounts.generate_user_session_token(user)
      assert user_token = Repo.get_by(UserToken, token: token)
      assert user_token.authenticated_at == authenticated_at
      assert DateTime.compare(user_token.inserted_at, authenticated_at) == :gt
    end
  end

  describe "get_user_by_session_token/1" do
    setup do
      user = user_fixture()
      token = Accounts.generate_user_session_token(user)
      %{user: user, token: token}
    end

    test "returns user by token", %{user: user, token: token} do
      assert {session_user, token_inserted_at} = Accounts.get_user_by_session_token(token)
      assert session_user.id == user.id
      assert session_user.authenticated_at != nil
      assert token_inserted_at != nil
    end

    test "does not return user for invalid token" do
      refute Accounts.get_user_by_session_token("oops")
    end

    test "does not return user for expired token", %{token: token} do
      dt = ~U[2020-01-01 00:00:00Z]

      assert {1, nil} =
               Repo.update_all(from(t in UserToken, where: t.token == ^token),
                 set: [expires_at: dt]
               )

      refute Accounts.get_user_by_session_token(token)
    end
  end

  describe "get_user_by_magic_link_token/1" do
    setup do
      user = user_fixture()
      {encoded_token, _hashed_token} = generate_user_magic_link_token(user)
      %{user: user, token: encoded_token}
    end

    test "returns user by token", %{user: user, token: token} do
      assert session_user = Accounts.get_user_by_magic_link_token(token)
      assert session_user.id == user.id
    end

    test "does not return user for invalid token" do
      refute Accounts.get_user_by_magic_link_token("oops")
    end

    test "does not return user for expired token", %{token: token} do
      {count, nil} = Repo.update_all(UserToken, set: [inserted_at: ~N[2020-01-01 00:00:00]])
      assert count >= 1
      refute Accounts.get_user_by_magic_link_token(token)
    end
  end

  describe "login_user_by_magic_link/1" do
    test "confirms user and expires tokens" do
      user = unconfirmed_user_fixture()
      refute user.confirmed_at
      {encoded_token, hashed_token} = generate_user_magic_link_token(user)

      assert {:ok, {user, [%{token: ^hashed_token}]}} =
               Accounts.login_user_by_magic_link(encoded_token)

      assert user.confirmed_at
    end

    test "returns user and (deleted) token for confirmed user" do
      user = user_fixture()
      assert user.confirmed_at
      {encoded_token, _hashed_token} = generate_user_magic_link_token(user)
      assert {:ok, {%User{id: id}, []}} = Accounts.login_user_by_magic_link(encoded_token)
      assert id == user.id
      # one time use only
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(encoded_token)
    end

    test "refuses an unconfirmed preseeded password without crashing" do
      user = unconfirmed_user_fixture()

      {1, nil} =
        Repo.update_all(from(u in User, where: u.id == ^user.id),
          set: [hashed_password: "hashed"]
        )

      {encoded_token, _hashed_token} = generate_user_magic_link_token(user)

      assert {:error, :credential_recovery_required} =
               Accounts.login_user_by_magic_link(encoded_token)

      refute Accounts.get_user!(user.id).confirmed_at
    end
  end

  describe "delete_user_session_token/1" do
    test "deletes the token" do
      user = user_fixture()
      token = Accounts.generate_user_session_token(user)
      assert Accounts.delete_user_session_token(token) == :ok
      refute Accounts.get_user_by_session_token(token)
    end
  end

  describe "deliver_login_instructions/2" do
    setup do
      %{user: unconfirmed_user_fixture()}
    end

    test "sends token through notification", %{user: user} do
      token =
        extract_user_token(fn url ->
          Accounts.deliver_login_instructions(user, url)
        end)

      {:ok, token} = Base.url_decode64(token, padding: false)
      assert user_token = Repo.get_by(UserToken, token: :crypto.hash(:sha256, token))
      assert user_token.user_id == user.id
      assert user_token.sent_to == user.email
      assert user_token.context == "login"
    end
  end

  describe "inspect/2 for the User module" do
    test "does not include password" do
      refute inspect(%User{password: "123456"}) =~ "password: \"123456\""
    end
  end
end
