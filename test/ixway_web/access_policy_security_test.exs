defmodule IxwayWeb.AccessPolicySecurityTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Accounts.{AccessGrant, Scope, User, UserToken}
  alias Ixway.{Commands, Execution, Repo}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias IxwayWeb.{AccessPolicy, ComponentAccess}

  test "component reloads recheck current authority after the mutation commits" do
    user = user_fixture()

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, current_scope: Scope.for_user(user), flash: %{}}
    }

    assert {:noreply, refused} =
             ComponentAccess.event(IxwayWeb.ProviderManagerComponent, "save", socket, fn socket ->
               Commands.after_commit(fn ->
                 Repo.update!(Ecto.Changeset.change(user, status: "suspended"))
               end)

               ComponentAccess.after_command(socket, fn current ->
                 send(self(), :sensitive_reload)
                 {:noreply, current}
               end)
             end)

    assert refused.assigns.flash["error"]
    refute_received :sensitive_reload
  end

  test "component validation reloads occur after rollback and retain the rejected input" do
    user = user_fixture()

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        current_scope: Scope.for_user(user),
        flash: %{},
        draft: "rejected input"
      }
    }

    assert {:noreply, returned} =
             ComponentAccess.event(
               IxwayWeb.ProviderManagerComponent,
               "save_model",
               socket,
               fn socket ->
                 Repo.update!(Ecto.Changeset.change(user, content_read: false))
                 assert {:error, :invalid} = Repo.transact(fn -> {:error, :invalid} end)

                 ComponentAccess.after_validation(socket, fn current ->
                   assert Repo.get!(User, user.id).content_read
                   assert current.assigns.draft == "rejected input"
                   send(self(), :committed_reload)
                   {:noreply, current}
                 end)
               end
             )

    assert returned.assigns.draft == "rejected input"
    assert_received :committed_reload
  end

  test "reconciliation downloads require a current explicit export grant" do
    user = user_fixture(%{role: "owner", export_aggregate: false})
    denied = Scope.for_user(user)
    assert AccessPolicy.full_dashboard?(denied)
    refute AccessPolicy.event_allowed?(IxwayWeb.ReconcileLive, "download", denied)

    user = Repo.update!(Ecto.Changeset.change(user, export_aggregate: true))
    permitted = Scope.for_user(user)
    assert AccessPolicy.event_allowed?(IxwayWeb.ReconcileLive, "download", permitted)

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, current_scope: permitted, flash: %{}}
    }

    assert {:noreply, ^socket} =
             AccessPolicy.event(IxwayWeb.ReconcileLive, "download", %{}, socket, fn _, s ->
               send(self(), :download_delivered)
               {:noreply, s}
             end)

    assert_received :download_delivered

    Repo.update!(
      Ecto.Changeset.change(user,
        export_aggregate: false,
        access_version: user.access_version + 1
      )
    )

    refute AccessPolicy.event_allowed?(IxwayWeb.ReconcileLive, "download", permitted)

    assert {:noreply, refused} =
             AccessPolicy.event(IxwayWeb.ReconcileLive, "download", %{}, socket, fn _, s ->
               send(self(), :download_delivered)
               {:noreply, s}
             end)

    assert refused.assigns.flash["error"]
    refute_received :download_delivered
  end

  test "scoped readers can view their answer without seeing unavailable export controls", %{
    conn: conn
  } do
    {:ok, project} =
      Execution.create_project(%{
        name: "Export UI",
        slug: "export-ui-#{System.unique_integer([:positive])}"
      })

    spec =
      Jason.encode!(%{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "aggregate" => [%{"count" => true}]
      })

    for role <- ["analyst", "member"] do
      user =
        user_fixture(%{
          role: role,
          people_read: false,
          content_read: false,
          export_aggregate: false,
          export_content: false
        })

      Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: role})
      {:ok, view, _} = live(log_in_user(conn, user), "/explore")
      view |> form("#explore-spec-form", %{"spec" => spec}) |> render_submit()
      assert has_element?(view, "#explore-result")
      refute has_element?(view, "#explore-export")
      refute has_element?(view, "#explore-export-prose")
    end
  end

  test "global dashboards hide aggregate export links without the explicit grant", %{conn: conn} do
    user = user_fixture(%{role: "owner", export_aggregate: false})
    conn = log_in_user(conn, user)
    {:ok, spend, _} = live(conn, "/spend")
    render_async(spend)

    for id <- ["spend-models-export", "spend-keys-export", "spend-people-export"],
        do: refute(has_element?(spend, "##{id}"))

    {:ok, savings, _} = live(conn, "/savings")
    render_async(savings)
    refute has_element?(savings, "#savings-download")
  end

  describe "configuration pages after global privacy changes" do
    setup do
      key = "query.prose_visible"
      cached = :ets.lookup(SettingsCache.table(), key)

      on_exit(fn ->
        :ets.delete(SettingsCache.table(), key)
        Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
      end)

      assert {:ok, _} = Settings.put(key, true)
      %{policy_key: key}
    end

    test "administrative and personal setup pages retain their permitted interactions", ctx do
      conn = log_in_user(ctx.conn, user_fixture(%{role: "owner"}))

      views =
        for path <- [
              "/configure/data",
              "/configure/access",
              "/users/security",
              "/users/settings",
              "/me/keys/connect",
              "/api-docs"
            ] do
          {:ok, view, _} = live(conn, path)
          view
        end

      assert {:ok, _} = Settings.put(ctx.policy_key, false)

      for view <- views do
        send(view.pid, :authorization_refresh)
        assert render(view) != ""
        assert Process.alive?(view.pid)
      end
    end

    test "the privacy editor still withdraws revoked role authority", ctx do
      user = user_fixture(%{role: "owner"})
      {:ok, view, _} = live(log_in_user(ctx.conn, user), "/configure/data")
      assert {:ok, _} = Settings.put(ctx.policy_key, false)
      assert has_element?(view, "#enterprise-posture")

      Repo.update!(Ecto.Changeset.change(user, role: "analyst"))
      send(view.pid, :authorization_refresh)
      assert_redirect(view, "/me")
    end

    test "external privacy edits reload the editor before its next permitted command", ctx do
      user = user_fixture(%{role: "owner"})
      {:ok, view, _} = live(log_in_user(ctx.conn, user), "/configure/data")
      assert {:ok, _} = Settings.put(ctx.policy_key, false)

      refute has_element?(view, ~s(#setting-query-prose_visible input.toggle[checked]))

      view
      |> form("#setting-query-prose_visible",
        setting: %{key: ctx.policy_key, value: "true"}
      )
      |> render_submit()

      save_review(view)

      assert Settings.value!(ctx.policy_key)

      assert has_element?(view, ~s(#setting-query-prose_visible input.toggle[checked]))
    end

    test "the privacy editor remains readable but cannot save without current persisted MFA",
         ctx do
      user = user_fixture(%{role: "owner"})
      {:ok, view, _} = live(log_in_user(ctx.conn, user), "/configure/data")
      assert {:ok, _} = Settings.put(ctx.policy_key, false)
      assert has_element?(view, "#enterprise-posture")

      expired = DateTime.add(DateTime.utc_now(:second), -7201, :second)

      # Current browser activity does not make old MFA fresh.
      Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
        set: [mfa_verified_at: expired]
      )

      send(view.pid, :authorization_refresh)
      assert has_element?(view, "#settings-reauthenticate")
      assert has_element?(view, "#enterprise-posture[disabled]")

      assert render_hook(view, "save_setting", %{
               "setting" => %{"key" => ctx.policy_key, "value" => "true"}
             }) =~ "Sign in again before saving changes"

      refute Settings.value!(ctx.policy_key)
    end

    test "project administration still withdraws revoked project membership", ctx do
      user = user_fixture(%{role: "member"})

      {:ok, project} =
        Execution.create_project(%{
          name: "Policy editor grant",
          slug: "policy-editor-#{System.unique_integer([:positive])}"
        })

      grant =
        Repo.insert!(%AccessGrant{
          user_id: user.id,
          project_id: project.id,
          role: "project_admin"
        })

      {:ok, view, _} = live(log_in_user(ctx.conn, user), "/configure/access")
      assert {:ok, _} = Settings.put(ctx.policy_key, false)
      send(view.pid, :authorization_refresh)
      assert render(view) != ""

      Repo.delete!(grant)
      send(view.pid, :authorization_refresh)
      assert_redirect(view, "/me")
    end

    test "personal setup still withdraws suspended account sessions", ctx do
      user = user_fixture()
      {:ok, view, _} = live(log_in_user(ctx.conn, user), "/users/security")
      assert {:ok, _} = Settings.put(ctx.policy_key, false)
      send(view.pid, :authorization_refresh)
      assert has_element?(view, "#begin-totp")

      Repo.update!(Ecto.Changeset.change(user, status: "suspended"))
      send(view.pid, :authorization_refresh)
      assert_redirect(view, "/users/log-in")
    end
  end
end
