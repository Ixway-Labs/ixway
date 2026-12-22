defmodule IxwayWeb.ReauthenticationReadTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Repo}
  alias Ixway.Accounts.UserToken
  alias IxwayWeb.{AccessPolicy, InsightsLive}

  setup :register_and_log_in_owner

  setup do
    original = Application.fetch_env(:ixway, :demo_runtime)

    on_exit(fn ->
      case original do
        {:ok, runtime} -> Application.put_env(:ixway, :demo_runtime, runtime)
        :error -> Application.delete_env(:ixway, :demo_runtime)
      end
    end)

    :ok
  end

  for read_only <- [false, true] do
    @read_only read_only

    test "Purpose measure remains readable after assurance expires (read_only=#{read_only})",
         ctx do
      Application.put_env(:ixway, :demo_runtime, %{read_only: @read_only})
      {:ok, view, _} = live(ctx.conn, "/insights")
      render_async(view)
      expire(ctx.user)

      view |> element("#purpose-measure-turns") |> render_click()
      assert has_element?(view, "#purpose-measure-turns[aria-pressed='true']")
      # The shared panel draws its chart, or its empty state when nothing is labeled.
      assert has_element?(view, "#purpose-turns-viz, #category-mix-empty")
      refute has_element?(view, "#reauthentication-required")

      view |> element("#purpose-measure-money") |> render_click()
      assert has_element?(view, "#purpose-measure-money[aria-pressed='true']")
      refute has_element?(view, "#reauthentication-required")
    end

    test "Outputs visibility remains readable after assurance expires (read_only=#{read_only})",
         ctx do
      Application.put_env(:ixway, :demo_runtime, %{read_only: @read_only})
      {:ok, view, _} = live(ctx.conn, "/outputs")
      render_async(view)
      expire(ctx.user)

      view |> element("#outputs-hide-files") |> render_click()
      assert has_element?(view, "#outputs-hide-files[aria-pressed='true']")
      refute has_element?(view, "#reauthentication-required")

      view |> element("#outputs-hide-files") |> render_click()
      assert has_element?(view, "#outputs-hide-files[aria-pressed='false']")
      refute has_element?(view, "#reauthentication-required")
    end
  end

  test "display admission stays specific to the page and does not admit commands", ctx do
    expire(ctx.user)
    caller = Access.scope(ctx.user)
    refute Access.assured?(caller)
    assert AccessPolicy.event_allowed?(InsightsLive, "measure", caller)
    assert AccessPolicy.event_allowed?(IxwayWeb.OutputLive.Index, "hide_files", caller)
    refute AccessPolicy.event_allowed?(InsightsLive, "hide_files", caller)
    refute AccessPolicy.event_allowed?(IxwayWeb.OutputLive.Index, "measure", caller)
    refute AccessPolicy.event_allowed?(IxwayWeb.SettingsLive, "save_setting", caller)
    refute AccessPolicy.event_allowed?(IxwayWeb.OverviewLive, "scan", caller)
    refute AccessPolicy.event_allowed?(InsightsLive, "unknown_command", caller)
  end

  test "readers without administrative authority can use display controls", ctx do
    user = Ixway.AccountsFixtures.user_fixture(%{role: "leader"})
    conn = log_in_user(ctx.conn, user)
    expire(user)
    refute Access.permitted_for?(Access.scope(user), :operator_manage, nil)

    {:ok, purpose, _} = live(conn, "/insights")
    render_async(purpose)
    purpose |> element("#purpose-measure-turns") |> render_click()
    assert has_element?(purpose, "#purpose-measure-turns[aria-pressed='true']")
    refute has_element?(purpose, "#reauthentication-required")

    {:ok, outputs, _} = live(conn, "/outputs")
    render_async(outputs)
    outputs |> element("#outputs-hide-files") |> render_click()
    assert has_element?(outputs, "#outputs-hide-files[aria-pressed='true']")
    refute has_element?(outputs, "#reauthentication-required")
  end

  test "display interactions still withdraw access when the account is suspended", ctx do
    {:ok, view, _} = live(ctx.conn, "/insights")
    render_async(view)
    Repo.update!(Ecto.Changeset.change(ctx.user, status: "suspended"))

    view |> element("#purpose-measure-turns") |> render_click()
    assert_redirect(view, "/users/log-in")
  end

  defp expire(user) do
    Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )
  end
end
