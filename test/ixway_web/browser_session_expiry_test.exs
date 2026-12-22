defmodule IxwayWeb.BrowserSessionExpiryTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures

  alias Ixway.{Accounts, Execution, Repo}
  alias Ixway.Accounts.UserToken
  alias Ixway.Execution.Project
  alias Ixway.Operator.{Setting, SettingsCache}
  alias IxwayWeb.{BrowserSession, UserAuth}

  setup %{conn: conn} do
    user = user_fixture(%{role: "owner"})
    conn = log_in_user(conn, user)
    token = get_session(conn, :user_token)
    %{conn: conn, token: token, user: user, rows: from(t in UserToken, where: t.token == ^token)}
  end

  test "a legacy session stays usable after twenty minutes and expires at two hours", ctx do
    past = DateTime.add(DateTime.utc_now(:second), -1200)

    Repo.update_all(ctx.rows,
      set: [authenticated_at: past, expires_at: nil, active_at: nil, idle_timeout_minutes: nil]
    )

    {:ok, view, _} = live(ctx.conn, "/configure/routing")
    render_hook(view, "browser_activity", %{})
    assert %{authenticated_at: ^past, active_at: nil} = Repo.one!(ctx.rows)

    Repo.update_all(ctx.rows,
      set: [authenticated_at: DateTime.add(DateTime.utc_now(:second), -7200)]
    )

    assert Accounts.browser_session(ctx.token) == {:error, :expired}
    assert redirected_to(get(ctx.conn, "/configure/routing")) =~ "/users/log-in?resume="
  end

  test "the disconnected dashboard and its children share the HTTP browser lookup", ctx do
    owner = self()
    handler = {__MODULE__, make_ref()}
    token = ctx.token

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == owner and metadata[:source] == "users_tokens" and
             token in (metadata[:params] || []) do
          send(owner, {:browser_lookup, handler})
        end
      end,
      nil
    )

    try do
      html = ctx.conn |> get("/organization") |> html_response(200)
      assert html =~ ~s(id="ask-drawer-live")
      assert html =~ ~s(id="pinned-queries-live")
      assert_received {:browser_lookup, ^handler}
      refute_received {:browser_lookup, ^handler}
    after
      :telemetry.detach(handler)
    end
  end

  test "the connected mount rechecks the session and validates the current browser path", ctx do
    report_id = Ecto.UUID.generate()

    responses =
      for hint <- ["/sessions/#{report_id}?view=timeline&next=//outside", "//outside.test"] do
        ctx.conn
        |> put_connect_params(%{"browser_path" => hint})
        |> get("/configure/routing")
      end

    Repo.update_all(ctx.rows, set: [expires_at: DateTime.utc_now(:second)])

    for {response, expected} <-
          Enum.zip(responses, ["/sessions/#{report_id}?view=timeline", "/configure/routing"]) do
      assert html_response(response, 200) =~ "browser-session"

      assert {:error, {:redirect, %{to: "/users/log-in?resume=" <> _ = path}}} = live(response)

      assert redirected_to(sign_in_to(path, ctx.user)) == expected
    end
  end

  test "the timer measures time remaining against the database sample" do
    sampled = ~U[2019-01-01 00:00:00Z]
    hard_deadline = DateTime.add(sampled, 90)

    socket =
      BrowserSession.refresh(%Phoenix.LiveView.Socket{transport_pid: self()}, %{
        idle_deadline: nil,
        hard_deadline: hard_deadline,
        sampled_at: sampled
      })

    assert socket.assigns.browser_session_warning == :hard
    assert {^hard_deadline, timer} = socket.private.browser_session_timer
    assert Process.cancel_timer(timer) in 89_000..90_000
  end

  test "one dashboard root handles activity, without touching from page and nested events", ctx do
    prior_activity = DateTime.add(DateTime.utc_now(:second), -90)
    Repo.update_all(ctx.rows, set: [active_at: prior_activity])

    {:ok, view, _} = live(ctx.conn, "/organization")
    assert has_element?(view, ~s(#browser-session[phx-hook="BrowserActivity"]))
    drawer = find_live_child(view, "ask-drawer-live")
    pins = find_live_child(view, "pinned-queries-live")
    assert drawer && pins
    refute browser_timer(drawer)
    refute browser_timer(pins)
    assert browser_timer(view)

    send(view.pid, :authorization_refresh)
    render(view)
    render_hook(drawer, "location", %{"location" => "/organization"})
    render_hook(drawer, "browser_activity", %{})
    render_hook(view, "browser_activity", %{"timestamp" => "forged"})
    assert Repo.one!(ctx.rows).active_at == prior_activity

    render_hook(view, "browser_activity", %{})
    first = Repo.one!(ctx.rows).active_at
    assert DateTime.after?(first, prior_activity)

    render_hook(view, "browser_activity", %{})
    assert Repo.one!(ctx.rows).active_at == first
  end

  test "an idle-warning timer rechecks shared activity and ignores the stale timeout", ctx do
    now = DateTime.utc_now(:second)

    Repo.update_all(ctx.rows,
      set: [active_at: DateTime.add(now, -59 * 60), idle_timeout_minutes: 60]
    )

    {:ok, view, _} = live(ctx.conn, "/configure/routing")
    assert has_element?(view, "#browser-session-warning", "due to inactivity")
    {_old_deadline, old_ref} = browser_timer(view)

    # This other tab uses the same token and extends the same persisted idle deadline.
    {:ok, other, _} = live(ctx.conn, "/configure/routing")
    render_hook(other, "browser_activity", %{})
    send(view.pid, {:timeout, old_ref, :browser_session_deadline})
    refute has_element?(view, "#browser-session-warning")

    Repo.update_all(ctx.rows, set: [active_at: DateTime.add(now, -3600)])
    send(view.pid, {:timeout, old_ref, :browser_session_deadline})
    assert has_element?(view, "#browser-session")
    {_deadline, current_ref} = browser_timer(view)
    refute current_ref == old_ref
    send(view.pid, {:timeout, current_ref, :browser_session_deadline})
    {path, flash} = assert_redirect(view)
    assert path =~ "/users/log-in?resume="
    assert flash["error"] =~ "Your session expired."
  end

  test "a connected dashboard warns and ends at its actual hard deadline", ctx do
    deadline = DateTime.add(DateTime.utc_now(:second), 4)
    Repo.update_all(ctx.rows, set: [expires_at: deadline])
    {:ok, view, _} = live(ctx.conn, "/me")
    assert has_element?(view, "#browser-session-warning", "maximum duration")

    {path, flash} = assert_redirect(view, 6_000)
    assert path =~ "/users/log-in?resume="
    assert flash["error"] =~ "Your session expired."
    assert Accounts.browser_session(ctx.token) == {:error, :expired}
  end

  test "expired HTTP navigation returns only the same account to a safe report detail", ctx do
    id = Ecto.UUID.generate()
    Repo.update_all(ctx.rows, set: [expires_at: DateTime.utc_now(:second)])

    response = get(ctx.conn, "/sessions/#{id}?view=timeline&turn=3&q=private&next=//remote")
    path = redirected_to(response)
    assert path =~ "/users/log-in?resume="
    refute path =~ id
    assert response.assigns.current_scope == nil
    assert response.resp_cookies["_ixway_web_user_remember_me"].max_age == 0

    logged_in = sign_in_to(path, ctx.user)
    assert redirected_to(logged_in) == "/sessions/#{id}?turn=3&view=timeline"

    other = user_fixture()
    assert redirected_to(sign_in_to(path, other)) == "/me"
    assert redirected_to(sign_in_to(path <> ".tampered", ctx.user)) == "/me"
  end

  test "a waiting login can continue only after the ticket account signs in in another tab",
       ctx do
    Repo.update_all(ctx.rows, set: [expires_at: DateTime.utc_now(:second)])
    path = ctx.conn |> get("/configure/routing") |> redirected_to()

    html = build_conn() |> get(path) |> html_response(200)
    assert html =~ ~s(name="ixway-session-recovery" content="#{path}")
    refute html =~ ~s(name="ixway-session")

    other = user_fixture(%{role: "owner"})
    wrong_account = build_conn() |> log_in_user(other) |> get(path)
    assert html_response(wrong_account, 200) =~ "ixway-session-recovery"

    same_account = build_conn() |> log_in_user(ctx.user) |> get(path)
    assert redirected_to(same_account) == "/configure/routing"
  end

  test "a failed passkey attempt retains the ordinary return ticket", ctx do
    Repo.update_all(ctx.rows, set: [expires_at: DateTime.utc_now(:second)])
    path = ctx.conn |> get("/configure/routing") |> redirected_to()

    response = post(build_conn(), "/users/log-in/passkey", receipt: "expired", return_to: path)
    assert redirected_to(response) == path
  end

  test "an expired settings draft is account and page bound and awaits explicit Save", ctx do
    on_exit(fn -> SettingsCache.delete("gateway.raw_capture") end)
    {:ok, view, _} = live(ctx.conn, "/configure/data")

    view
    |> form("#setting-gateway-raw_capture", setting: %{value: "false"})
    |> render_change()

    assert has_element?(view, "#review-bar-count", "1 unsaved change")
    refute Repo.get(Setting, "gateway.raw_capture")
    return = expire_view(ctx.rows, view, :idle)

    {:ok, login, _} = live(build_conn(), return)

    assert has_element?(
             login,
             ~s(#login_form_password_return_to[value="#{return}"])
           )

    # A primary sign-in without privileged assurance can return to review.
    {magic, _raw_token} = generate_user_magic_link_token(ctx.user)
    logged_in = post(build_conn(), ~p"/users/log-in", user: %{token: magic, return_to: return})
    destination = redirected_to(logged_in)
    assert destination =~ "/configure/data?draft="
    refute Repo.get(Setting, "gateway.raw_capture")
    refute UserAuth.privileged_return_to?(return)

    token = URI.decode_query(URI.parse(destination).query)["draft"]
    changed_page = "/configure/routing?draft=" <> token
    {:ok, wrong_page, _} = live(log_in_user(build_conn(), ctx.user), changed_page)
    refute has_element?(wrong_page, "#review-bar")

    {:ok, restored, _} = live(log_in_user(build_conn(), ctx.user), destination)
    assert has_element?(restored, "#review-bar-count", "1 unsaved change")
    refute Repo.get(Setting, "gateway.raw_capture")
    restored |> element("#review-bar-save") |> render_click()
    assert Repo.get(Setting, "gateway.raw_capture")
  end

  test "a pre-upgrade verification draft saves only on the matching settings page", ctx do
    key = "gateway.raw_capture"
    on_exit(fn -> SettingsCache.delete(key) end)

    payload = :erlang.term_to_binary({ctx.user.id, [{key, false, 0}]}, compressed: 9)

    token =
      Plug.Crypto.encrypt(
        IxwayWeb.Endpoint.config(:secret_key_base),
        "configure review draft",
        payload,
        max_age: 1800
      )

    {:ok, wrong_page, _} = live(ctx.conn, "/configure/routing?draft=#{token}")
    refute has_element?(wrong_page, "#review-bar")
    refute Repo.get(Setting, key)

    {:ok, restored, _} = live(ctx.conn, "/configure/data?draft=#{token}")
    render(restored)
    assert %Setting{value: %{"value" => false}} = Repo.get(Setting, key)
  end

  test "a project draft stays staged through hard expiry and returns to its selected project",
       ctx do
    {:ok, project} =
      Execution.create_project(%{name: "Browser recovery", slug: "browser-recovery"})

    {:ok, view, _} = live(ctx.conn, "/configure/access?tab=projects")
    render_hook(view, "select", %{"kind" => "project", "id" => project.id})

    render_hook(view, "stage_setting", %{
      "change" => "observe_only",
      "project" => project.id,
      "value" => "true"
    })

    assert has_element?(view, "#review-bar-count", "1 unsaved change")

    return = expire_view(ctx.rows, view, :hard)
    logged_in = sign_in_to(return, ctx.user)
    destination = redirected_to(logged_in)
    assert destination =~ "/configure/access?draft="
    {:ok, restored, _} = live(log_in_user(build_conn(), ctx.user), destination)
    assert has_element?(restored, "#project-#{project.id}")
    assert has_element?(restored, "#review-bar-count", "1 unsaved change")
    refute Repo.get!(Project, project.id).observe_only

    restored |> element("#review-bar-save") |> render_click()
    assert Repo.get!(Project, project.id).observe_only
  end

  test "revoking a mounted token clears retained browser data and redirects without recovery",
       ctx do
    {:ok, view, _} = live(ctx.conn, "/configure/routing")
    Accounts.delete_user_session_token(ctx.token)
    send(view.pid, :authorization_refresh)

    assert_push_event(view, "access_revoked", %{})
    {path, flash} = assert_redirect(view)
    assert path == "/users/log-in"
    assert flash["error"] =~ "Your access changed"
  end

  for reason <- [:expired, :invalid] do
    @loss_reason reason

    test "an explicit logout with a signed #{@loss_reason} token revokes live derivatives", ctx do
      {:ok, user, _deadlines} = Accounts.browser_session(ctx.token)
      derivative = Accounts.generate_user_session_token(user, reissue: true)

      Repo.update_all(ctx.rows, set: session_loss_fields(@loss_reason))
      assert Accounts.browser_session(ctx.token) == {:error, @loss_reason}
      assert {:ok, _, _} = Accounts.browser_session(derivative)

      response = delete(ctx.conn, "/users/log-out")
      assert redirected_to(response) == "/"
      refute response.assigns.current_scope
      refute get_session(response, :user_token)
      assert Accounts.browser_session(derivative) == {:error, :invalid}
    end
  end

  test "canonical return excludes downloads, credentials and unrecognized input" do
    for path <- [
          "//example.invalid/sessions",
          "/spend/export.csv",
          "/users/settings/confirm-email/secret",
          "/configure/mcp-changes/credential/#{String.duplicate("A", 43)}",
          "/users/log-out"
        ] do
      refute BrowserSession.path(path)
    end

    assert BrowserSession.path("/configure/access?tab=security&draft=secret") ==
             "/configure/access?tab=security"
  end

  defp session_loss_fields(:expired),
    do: [active_at: DateTime.add(DateTime.utc_now(:second), -5, :hour)]

  defp session_loss_fields(:invalid),
    do: [authenticated_at: DateTime.add(DateTime.utc_now(:second), 1, :hour)]

  defp browser_timer(view), do: :sys.get_state(view.pid).socket.private[:browser_session_timer]

  defp expire_view(rows, view, :idle) do
    Repo.update_all(rows,
      set: [active_at: DateTime.add(DateTime.utc_now(:second), -3600), idle_timeout_minutes: 60]
    )

    complete_expiry(view)
  end

  defp expire_view(rows, view, :hard) do
    Repo.update_all(rows, set: [expires_at: DateTime.utc_now(:second)])
    complete_expiry(view)
  end

  defp complete_expiry(view) do
    send(view.pid, :authorization_refresh)
    assert_push_event(view, "access_revoked", %{})
    {path, _flash} = assert_redirect(view)
    path
  end

  defp sign_in_to(path, user) do
    build_conn()
    |> Map.replace!(:secret_key_base, IxwayWeb.Endpoint.config(:secret_key_base))
    |> init_test_session(%{user_return_to: path})
    |> Phoenix.Controller.fetch_flash([])
    |> UserAuth.log_in_user(user)
  end
end
