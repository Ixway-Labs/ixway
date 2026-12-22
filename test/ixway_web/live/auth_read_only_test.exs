defmodule IxwayWeb.AuthReadOnlyTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  alias Ixway.{Accounts, Repo}
  alias Ixway.Accounts.{User, UserToken}

  setup do
    Ixway.GlobalState.isolate()
    previous = Application.fetch_env(:ixway, :demo_runtime)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ixway, :demo_runtime, value)
        :error -> Application.delete_env(:ixway, :demo_runtime)
      end
    end)

    :ok
  end

  test "anonymous websocket registration cannot use a valid invitation in the showcase", %{
    conn: conn
  } do
    attrs = invited_user_attributes()
    before_users = Repo.aggregate(User, :count)
    before_tokens = Repo.aggregate(UserToken, :count)
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    {:ok, view, _} = live(conn, ~p"/users/register")

    render_submit(view, "save", %{
      "user" => Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    })

    assert has_element?(view, "#flash-error", "An active invitation for this email is required")

    assert Repo.aggregate(User, :count) == before_users
    assert Repo.aggregate(UserToken, :count) == before_tokens
  end

  test "anonymous websocket magic-link request is inert while password login and logout work", %{
    conn: conn
  } do
    user = user_fixture() |> set_password()
    Swoosh.TestAssertions.set_swoosh_global()
    flush_setup_mail()
    before_tokens = Repo.all(UserToken)
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    {:ok, view, _} = live(conn, ~p"/users/log-in")
    render_submit(view, "submit_magic", %{"user" => %{"email" => user.email}})
    assert Repo.all(UserToken) == before_tokens
    refute_received {:email, _}

    logged_in =
      post(build_conn(), ~p"/users/log-in", %{
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    assert {current, _} = Accounts.get_user_by_session_token(get_session(logged_in, :user_token))
    assert current.id == user.id
    logged_out = delete(recycle(logged_in), ~p"/users/log-out")
    refute get_session(logged_out, :user_token)
  end

  defp flush_setup_mail do
    receive do
      {:email, _} -> flush_setup_mail()
    after
      0 -> :ok
    end
  end
end
