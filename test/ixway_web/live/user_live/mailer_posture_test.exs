defmodule IxwayWeb.UserLive.MailerPostureTest do
  # The two mail postures a production deployment can be in besides "working
  # provider": the operator mailbox (no MAILER_* set), and a provider that
  # rejects delivery. `async: false` because both flip the global
  # `Ixway.Mailer` application env the rest of the suite reads.
  use IxwayWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures

  alias Ixway.Accounts

  defp put_mailer(config) do
    previous = Application.fetch_env!(:ixway, Ixway.Mailer)
    Application.put_env(:ixway, Ixway.Mailer, config)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Mailer, previous) end)
    :ok
  end

  describe "operator mailbox default (production without MAILER_*)" do
    setup do
      put_mailer(adapter: Ixway.Mailer.OperatorMailbox)
      previous_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_level) end)
      :ok
    end

    test "the login page says where the links go", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/log-in")

      assert has_element?(lv, "#operator-mailbox-notice", "private mailbox")
    end

    test "registration with an invitation protects addresses and tokens", %{conn: conn} do
      attrs = invited_user_attributes()

      log =
        capture_log(fn ->
          {:ok, lv, _html} =
            live(conn, ~p"/users/register?invitation=#{attrs.invitation_token}")

          lv |> form("#registration_form", user: attrs) |> render_submit()
          flash = assert_redirect(lv, "/users/log-in")
          assert flash["info"] =~ "private mailbox"

          confirm_from_mailbox(conn, attrs.email)
        end)

      refute log =~ attrs.email
      refute log =~ attrs.invitation_token
    end

    test "a requested magic link reaches only the mailbox", %{conn: conn} do
      user = unconfirmed_user_fixture()

      log =
        capture_log(fn ->
          {:ok, lv, _html} = live(conn, ~p"/users/log-in")

          lv
          |> form("#login_form_magic", user: %{email: user.email})
          |> render_submit()

          assert_redirect(lv, "/users/log-in")
          confirm_from_mailbox(conn, user.email)
        end)

      refute log =~ user.email
    end
  end

  defp confirm_from_mailbox(conn, address) do
    assert {:ok, body} = Ixway.Release.take_local_mail(address)
    assert {:error, :no_mail} = Ixway.Release.take_local_mail(address)
    [_, token] = Regex.run(~r{/users/log-in/([A-Za-z0-9_-]+)}, body)

    log =
      capture_log(fn ->
        assert {:ok, _view, _html} = live(conn, ~p"/users/log-in/#{token}")
      end)

    refute log =~ token
    refute log =~ address
  end

  describe "the local mailbox (development)" do
    setup do
      put_mailer(adapter: Swoosh.Adapters.Local)
    end

    test "registration's flash points at the mailbox, not an inbox", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/register")

      lv
      |> form("#registration_form", user: invited_user_attributes())
      |> render_submit()

      flash = assert_redirect(lv, "/users/log-in")
      assert flash["info"] =~ "/dev/mailbox"
      refute flash["info"] =~ "An email was sent"
    end
  end

  describe "a mailer that rejects delivery" do
    setup do
      # The fixture confirms its user through a delivered token, so it must run
      # while the working test adapter is still in place.
      user = user_fixture()
      put_mailer(adapter: Ixway.FailingMailAdapter)
      %{user: user}
    end

    test "registration survives: account committed, failure explained", %{conn: conn} do
      # The old behaviour was a `{:ok, _} =` crash after the insert, leaving an
      # account nobody could ever receive a login token for.
      {:ok, lv, _html} = live(conn, ~p"/users/register")
      email = unique_user_email()

      log =
        capture_log(fn ->
          lv
          |> form("#registration_form", user: invited_user_attributes(%{email: email}))
          |> render_submit()
        end)

      flash = assert_redirect(lv, "/users/log-in")
      assert flash["error"] =~ "could not be sent"
      assert Accounts.get_user_by_email(email)
      assert log =~ "could not send the login email"
      refute log =~ email
      refute log =~ "refused on purpose"
    end

    test "a magic-link request stays generic to strangers", %{conn: conn, user: user} do
      # The mailer only errors for addresses that have an account, so a
      # distinct flash here would confirm existence to whoever typed it.
      {:ok, lv, _html} = live(conn, ~p"/users/log-in")

      log =
        capture_log(fn ->
          lv
          |> form("#login_form_magic", user: %{email: user.email})
          |> render_submit()
        end)

      flash = assert_redirect(lv, "/users/log-in")
      assert flash["info"] =~ "If your email is in our system"
      assert log =~ "could not send a login email"
      refute log =~ user.email
      refute log =~ "refused on purpose"
    end
  end
end
