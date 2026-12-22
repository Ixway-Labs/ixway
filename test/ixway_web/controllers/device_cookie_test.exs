defmodule IxwayWeb.DeviceCookieTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Accounts.AuthAttempts

  @cookie "_ixway_web_device"

  defp sign_in(conn, user, password \\ nil) do
    post(conn, ~p"/users/log-in", %{
      user: %{email: user.email, password: password || valid_user_password()}
    })
  end

  setup do
    user = user_fixture(%{role: "owner"}) |> set_password()
    Ixway.Repo.query!("DELETE FROM account_auth_attempts")
    %{user: user}
  end

  defp exhaust_anonymous_budget(user),
    do: for(_ <- 1..10, do: AuthAttempts.allow?(:password, user.email))

  test "a successful sign-in sets a signed, HttpOnly, SameSite=Lax device cookie", %{
    conn: conn,
    user: user
  } do
    conn = sign_in(conn, user)
    assert get_session(conn, :user_token)
    assert %{value: value, http_only: true, same_site: "Lax"} = conn.resp_cookies[@cookie]
    # Signed, so the claim cannot be forged or edited by the client.
    assert value =~ ~r/\A[A-Za-z0-9_\-\.]+\z/
    refute value =~ user.id
  end

  test "the device cookie never authenticates by itself", %{conn: conn, user: user} do
    cookie = conn |> sign_in(user) |> Map.fetch!(:resp_cookies) |> Map.fetch!(@cookie)

    conn = build_conn() |> put_req_cookie(@cookie, cookie.value) |> get(~p"/users/settings")
    assert redirected_to(conn) == ~p"/users/log-in"
  end

  test "an owner on a known device is not locked out by anonymous guessing", %{
    conn: conn,
    user: user
  } do
    cookie = conn |> sign_in(user) |> Map.fetch!(:resp_cookies) |> Map.fetch!(@cookie)
    exhaust_anonymous_budget(user)

    # Without the cookie the budget is spent, so even the right password fails.
    refute get_session(sign_in(build_conn(), user), :user_token)

    # With the cookie the owner signs in; the cookie only selected the budget.
    known = build_conn() |> put_req_cookie(@cookie, cookie.value) |> sign_in(user)
    assert get_session(known, :user_token)
  end

  test "a forged or foreign cookie is budgeted as anonymous", %{conn: conn, user: user} do
    exhaust_anonymous_budget(user)

    forged = conn |> put_req_cookie(@cookie, "#{user.id}:AAAAAAAAAAAAAAAAAAAAAA") |> sign_in(user)
    refute get_session(forged, :user_token)

    other = user_fixture() |> set_password()
    foreign = build_conn() |> sign_in(other) |> Map.fetch!(:resp_cookies) |> Map.fetch!(@cookie)
    foreign = build_conn() |> put_req_cookie(@cookie, foreign.value) |> sign_in(user)
    refute get_session(foreign, :user_token)
  end

  test "wrong passwords on a known device are limited to ten per window", %{
    conn: conn,
    user: user
  } do
    cookie = conn |> sign_in(user) |> Map.fetch!(:resp_cookies) |> Map.fetch!(@cookie)

    for _ <- 1..10 do
      attempt = build_conn() |> put_req_cookie(@cookie, cookie.value) |> sign_in(user, "wrong")
      refute get_session(attempt, :user_token)
    end

    late = build_conn() |> put_req_cookie(@cookie, cookie.value) |> sign_in(user)
    refute get_session(late, :user_token)
  end

  test "the form POST charges the one per-account budget regardless of source", %{user: user} do
    for n <- 1..10 do
      conn = %{build_conn() | remote_ip: {203, 0, 113, n}}
      refute get_session(sign_in(conn, user, "wrong"), :user_token)
    end

    conn = %{build_conn() | remote_ip: {203, 0, 113, 99}}
    refute get_session(sign_in(conn, user), :user_token)
  end
end
