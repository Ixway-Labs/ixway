defmodule IxwayWeb.ExternalAccountTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Ixway.OIDCFixtures

  setup %{conn: conn} do
    {_, _, binding} = external_user_fixture()
    {token, user} = external_session_fixture(binding)
    %{conn: init_test_session(conn, %{user_token: token}), user: user}
  end

  test "account and security pages explain provider custody and offer no local credential forms",
       %{conn: conn} do
    {:ok, view, _} = live(conn, "/users/settings")
    assert has_element?(view, "#external-account-settings")
    refute has_element?(view, "#password_form")
    refute has_element?(view, "#email_form")
    {:ok, view, _} = live(conn, "/users/security")
    assert has_element?(view, "#external-account-security")
    refute has_element?(view, "#begin-totp")
    refute has_element?(view, "#totp-verify")
  end

  test "reauthentication offers provider verification and keeps the destination local", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/users/log-in?return_to=/configure/providers")

    for {id, provider} <- [{"oidc-login", "oidc"}, {"oidc-step-up", "oidc_step_up"}] do
      path = "/auth/#{provider}?" <> URI.encode_query(%{return_to: "/configure/providers"})
      assert has_element?(view, "##{id}[href='#{path}']")
    end

    refute has_element?(view, "#login_form_password")
    refute has_element?(view, "#reauth-security")
  end

  test "sign-in from an instance root lets the callback choose the current role's home" do
    conn = build_conn() |> init_test_session(%{user_return_to: "/"})
    {:ok, view, _} = live(conn, "/users/log-in")
    assert has_element?(view, "#oidc-login[href='/auth/oidc']")
    assert has_element?(view, "#oidc-step-up[href='/auth/oidc_step_up']")
    refute has_element?(view, "a[href*='workspace']")
  end
end
