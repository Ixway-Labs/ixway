defmodule Ixway.Accounts.AnonymousLockoutTest do
  use Ixway.DataCase, async: false
  import Ecto.Query
  import Ixway.AccountsFixtures
  alias Ixway.Accounts
  alias Ixway.Accounts.{AuthAttempts, UserToken}

  setup do
    Swoosh.TestAssertions.set_swoosh_global()
    user = user_fixture(%{role: "owner"}) |> set_password()
    # The fixture's own sign-in mail spent part of the budgets under test.
    Repo.query!("DELETE FROM account_auth_attempts")
    %{user: user, device: {user.id, "AAAAAAAAAAAAAAAAAAAAAA"}}
  end

  defp password(user, password, device \\ nil),
    do: Accounts.get_user_by_email_and_password(user.email, password, device: device)

  defp login_mail(user, source, device \\ nil),
    do: Accounts.deliver_login_instructions(user, & &1, source: source, device: device)

  describe "AuthAttempts keys" do
    test "IPv6 sources share a budget per /64, IPv4 sources stay distinct" do
      for _ <- 1..60, do: assert(AuthAttempts.allow?(:source, {0x2001, 0xDB8, 1, 2, 0, 0, 0, 1}))
      # Same /64, different interface identifier: the same client.
      refute AuthAttempts.allow?(:source, {0x2001, 0xDB8, 1, 2, 0xFFFF, 0, 0, 9})
      # A different /64 and an unrelated IPv4 are not affected.
      assert AuthAttempts.allow?(:source, {0x2001, 0xDB8, 1, 3, 0, 0, 0, 1})
      assert AuthAttempts.allow?(:source, {192, 0, 2, 1})

      assert AuthAttempts.source_key({0x2001, 0xDB8, 1, 2, 0, 0, 0, 1}) ==
               AuthAttempts.source_key({0x2001, 0xDB8, 1, 2, 7, 7, 7, 7})

      refute AuthAttempts.source_key({192, 0, 2, 1}) == AuthAttempts.source_key({192, 0, 2, 2})
    end
  end

  describe "password budget" do
    test "anonymous guessing is limited to ten per window however many sources take part", %{
      user: user
    } do
      for _ <- 1..10, do: refute(password(user, "bad"))
      refute password(user, valid_user_password())

      refute Accounts.get_user_by_email_and_password(
               String.upcase(user.email),
               valid_user_password()
             )
    end

    test "a stranger exhausting the anonymous budget cannot lock out the known device", %{
      user: user,
      device: device
    } do
      for _ <- 1..10, do: refute(password(user, "bad"))
      refute password(user, valid_user_password())

      assert password(user, valid_user_password(), device)
    end

    test "a device budget is finite and per device", %{user: user, device: device} do
      for _ <- 1..10, do: refute(password(user, "bad", device))
      refute password(user, valid_user_password(), device)
      # Another device of the same account is not affected by the first.
      assert password(user, valid_user_password(), {user.id, "BBBBBBBBBBBBBBBBBBBBBB"})
    end

    test "a claim for another account does not select a device budget", %{user: user} do
      other = user_fixture()
      foreign = {other.id, "AAAAAAAAAAAAAAAAAAAAAA"}
      for _ <- 1..10, do: refute(password(user, "bad", foreign))
      refute password(user, valid_user_password(), foreign)
      # And the claim's own account is not charged to its anonymous budget.
      assert Accounts.get_user_by_email_and_password(other.email, "wrong") == nil
    end

    test "device guessing never spends the anonymous budget", %{user: user, device: device} do
      for _ <- 1..10, do: refute(password(user, "bad", device))
      assert password(user, valid_user_password())
    end
  end

  describe "login links" do
    test "anonymous requests stay at the original five per window across sources", %{user: user} do
      results = for n <- 1..8, do: login_mail(user, {10, 0, 0, n})
      assert Enum.count(results, &match?({:ok, _}, &1)) == 5
    end

    test "an anonymous request does not revoke the owner's earlier link", %{user: user} do
      first = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
      for n <- 1..4, do: assert({:ok, _} = login_mail(user, {9, 9, 9, n}))
      assert Accounts.get_user_by_magic_link_token(first)
    end

    test "a known device still gets mail while the anonymous budget is exhausted", %{
      user: user,
      device: device
    } do
      for n <- 1..5, do: assert({:ok, _} = login_mail(user, {9, 9, 9, n}))
      assert {:error, :unavailable} = login_mail(user, {9, 9, 9, 9})
      assert {:ok, _} = login_mail(user, {9, 9, 9, 9}, device)
    end

    test "a device's mail budget is finite and never spends the anonymous one", %{
      user: user,
      device: device
    } do
      for _ <- 1..5, do: assert({:ok, _} = login_mail(user, {1, 1, 1, 1}, device))
      assert {:error, :unavailable} = login_mail(user, {1, 1, 1, 1}, device)
      assert {:ok, _} = login_mail(user, {2, 2, 2, 2})
    end

    test "a device cannot select a budget for a different account", %{user: user} do
      other = user_fixture()
      foreign = {other.id, "AAAAAAAAAAAAAAAAAAAAAA"}
      for n <- 1..5, do: assert({:ok, _} = login_mail(user, {7, 7, 7, n}, foreign))
      assert {:error, :unavailable} = login_mail(user, {7, 7, 7, 9}, foreign)
    end

    test "email-change mail ignores device claims and keeps its original budgets", %{
      user: user,
      device: device
    } do
      change = fn ->
        Accounts.deliver_user_update_email_instructions(
          %{user | email: unique_user_email()},
          user.email,
          & &1,
          device: device,
          current_password: valid_user_password()
        )
      end

      for _ <- 1..5, do: assert({:ok, _} = change.())
      assert {:error, :unavailable} = change.()
    end

    test "only login links beyond the newest nine are retired", %{user: user} do
      for n <- 1..10 do
        {_, row} = UserToken.build_email_token(user, "login")

        Repo.insert!(%{
          row
          | inserted_at: DateTime.add(DateTime.utc_now(:second), -n * 10, :second)
        })
      end

      assert {:ok, _} = login_mail(user, {10, 0, 0, 1})

      assert Repo.aggregate(
               from(t in UserToken, where: t.user_id == ^user.id and t.context == "login"),
               :count
             ) == 10
    end

    test "using a login link ends every other outstanding login link", %{user: user} do
      first = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
      second = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
      assert Accounts.get_user_by_magic_link_token(first)

      assert {:ok, {_user, _}} = Accounts.login_user_by_magic_link(second)
      refute Accounts.get_user_by_magic_link_token(first)
      refute Accounts.get_user_by_magic_link_token(second)
    end
  end
end
