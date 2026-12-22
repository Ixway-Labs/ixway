defmodule IxwayWeb.PrivacyDeliverySecurityTest do
  use Ixway.QueryCase, async: false

  import Ecto.Query
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn
  import Ixway.AccountsFixtures, only: [authenticated_fixture: 1]
  import IxwayWeb.ConnCase, only: [log_in_user: 2]
  import Ixway.SettingsFixtures, only: [preserve_settings: 1]
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.{Access, Repo, SavedQueries}
  alias Ixway.Accounts.{AccessGrant, User, UserToken}
  alias Ixway.Operator.Settings
  alias Ixway.Query.Scope
  alias IxwayWeb.ExploreExportController
  @endpoint IxwayWeb.Endpoint

  defmodule RevokingAdapter do
    @moduledoc false
    alias Plug.Adapters.Test.Conn

    defdelegate send_chunked(state, status, headers), to: Conn
    defdelegate send_resp(state, status, headers, body), to: Conn

    def chunk(state, body) do
      {:ok, body, next} = Conn.chunk(state, body)

      if state.chunks != "" and not state.revoked do
        state.revoke.()
        {:ok, body, %{next | revoked: true}}
      else
        {:ok, body, next}
      end
    end
  end

  setup do
    user =
      Repo.insert!(%User{
        email: "delivery-#{Ecto.UUID.generate()}@example.com",
        role: "analyst",
        status: "active",
        confirmed_at: DateTime.utc_now(:second)
      })
      |> authenticated_fixture()

    ids = seed_corpus()

    for project <- [alpha_project(), beta_project()] do
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: project,
        role: "analyst",
        people_read: true,
        content_read: true,
        export_aggregate: true,
        export_content: true
      })
    end

    Sandbox.mode(Repo, {:shared, self()})

    on_exit(fn ->
      Sandbox.checkout(Repo, sandbox: false)
      Repo.delete_all(from g in AccessGrant, where: g.user_id == ^user.id)
      Ixway.QueryCase.purge()
      Repo.delete!(Repo.get!(User, user.id))
      Sandbox.checkin(Repo)
    end)

    %{user: user, ids: ids, conn: build_conn()}
  end

  defp encode(spec), do: spec |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp count_spec,
    do: %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "aggregate" => [%{"count" => true}]
    }

  test "a shared project's boundary survives live refresh, rerun and CSV export", ctx do
    {:ok, spec} = Spec.parse(count_spec())

    {:ok, saved} =
      SavedQueries.save(ctx.user, "ixq-project boundary", spec,
        shared: true,
        project_id: alpha_project()
      )

    conn = log_in_user(ctx.conn, ctx.user)
    {:ok, view, _} = live(conn, "/explore")
    render_click(view, "load", %{"id" => saved.id})
    assert export_projects(view) == [alpha_project()]
    render_click(view, "run")
    html = render(view)
    assert export_projects(view) == [alpha_project()]

    [href | _] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a[href*='/explore/export.csv']")
      |> LazyHTML.attribute("href")

    response = get(conn, href)
    assert response.resp_body == "count\n4\n"
    # A forged boundary only intersects the caller's authorized population.
    response =
      get(conn, "/explore/export.csv", %{
        "spec" => encode(count_spec()),
        "projects" => [Ecto.UUID.generate()]
      })

    assert response.status == 403
  end

  test "CSV stops before another data chunk after its project export grant is revoked", ctx do
    assert_export_stops(ctx, "false", fn ->
      Repo.update_all(from(g in AccessGrant, where: g.user_id == ^ctx.user.id),
        set: [export_aggregate: false]
      )
    end)
  end

  test "content CSV stops when persisted MFA expires between data chunks", ctx do
    assert_export_stops(ctx, "true", fn ->
      expired = DateTime.add(DateTime.utc_now(:second), -7201, :second)

      Repo.update_all(from(t in UserToken, where: t.id == ^ctx.user.auth_session_id),
        set: [mfa_verified_at: expired]
      )
    end)
  end

  for {key, initial, withdrawn} <- [
        {"query.prose_visible", true, false},
        {"insights.individual_level", true, false},
        {"insights.min_group_size", 1, 3},
        {"insights.individual_narratives", true, false}
      ] do
    @key key
    @initial initial
    @withdrawn withdrawn
    test "CSV stops before another chunk after #{@key} changes without notification", ctx do
      source = preserve_settings([@key])
      assert {:ok, _} = Settings.put(@key, @initial, nil, source)

      assert_export_stops(ctx, "true", fn ->
        assert {:ok, _} = Settings.persist(@key, @withdrawn, nil, source)
        assert Settings.value!(@key) == @initial
      end)
    end
  end

  test "mixed reporting and member grants appear in Explore while personal-only scopes stay narrow",
       ctx do
    Repo.update_all(
      from(g in AccessGrant,
        where: g.user_id == ^ctx.user.id and g.project_id == ^beta_project()
      ),
      set: [role: "member"]
    )

    conn = log_in_user(ctx.conn, ctx.user)
    {:ok, view, _} = live(conn, "/explore")
    assert has_element?(view, "#explore-entity option[value=sessions]")
    assert has_element?(view, "#explore-entity option[value=spend]")
    spec = Jason.encode!(%{"from" => "sessions", "time_range" => %{"last" => "7d"}})
    view |> form("#explore-spec-form", %{"spec" => spec}) |> render_submit()
    assert has_element?(view, "#explore-result")
    assert render(view) =~ "ixq-alpha"
    refute render(view) =~ "ixq-batch"

    Repo.delete_all(
      from g in AccessGrant,
        where: g.user_id == ^ctx.user.id and g.project_id == ^alpha_project()
    )

    {:ok, personal, _} = live(conn, "/explore")
    refute has_element?(personal, "#explore-entity option[value=sessions]")
    assert has_element?(personal, "#explore-entity option[value=requests]")
    assert has_element?(personal, "#explore-entity option[value=keys]")
  end

  test "request tab and session window callbacks remain usable after persisted MFA expires",
       ctx do
    user =
      Repo.update!(
        Ecto.Changeset.change(ctx.user, role: "owner", people_read: true, content_read: true)
      )

    conn = log_in_user(ctx.conn, user)
    {browser_user, _} = Ixway.Accounts.get_user_by_session_token(get_session(conn, :user_token))
    expired = DateTime.add(DateTime.utc_now(:second), -7201, :second)

    Repo.update_all(from(t in UserToken, where: t.id == ^browser_user.auth_session_id),
      set: [mfa_verified_at: expired]
    )

    caller = Access.scope(browser_user)
    assert IxwayWeb.AccessPolicy.full_dashboard?(caller)
    refute Access.allowed?(caller, :operator_manage)
    {:ok, request, _} = live(conn, "/requests/#{ctx.ids.requests.r1}")
    request |> element("#tab-raw") |> render_click()
    assert has_element?(request, "#panel-raw")
    {:ok, session, _} = live(conn, "/sessions/#{ctx.ids.alpha_session}")
    render_click(session, "window", %{"from" => 20.0, "to" => 80.0})
    assert render(session) =~ String.slice(ctx.ids.alpha_session, 0, 8)
    refute IxwayWeb.AccessPolicy.event_allowed?(IxwayWeb.SessionLive.Show, "save", caller)
    refute IxwayWeb.AccessPolicy.event_allowed?(IxwayWeb.SettingsLive, "tab", caller)
  end

  test "actual Ask delta and async callbacks discard retained output when policy changes", ctx do
    key = "query.prose_visible"
    source = preserve_settings([key])
    assert {:ok, _} = Settings.put(key, true, nil, source)
    scope = Scope.for_user(ctx.user)

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: Access.scope(ctx.user),
        scope: scope,
        question_scope: scope,
        question_id: "question",
        status: :running,
        user_id: nil,
        usage_started_at: System.monotonic_time(:millisecond),
        answer: "private held text",
        results: %{private: "row"},
        page_context: %{private: "page"},
        tool_calls: [%{private: "tool"}],
        recent: []
      }
    }

    assert {:ok, permitted} =
             IxwayWeb.AskPanel.update(
               %{ask_event: {"question", {:text_delta, " permitted"}}},
               socket
             )

    assert permitted.assigns.answer == "private held text"
    assert permitted.assigns.activity == "Preparing response"

    assert {:noreply, completed} =
             IxwayWeb.AskPanel.handle_async(
               :ask,
               {:ok,
                %{
                  outcome: "answered",
                  answer: "authorized final answer",
                  results: %{private: "final row"},
                  tool_calls: [%{private: "final tool"}],
                  cost: %{},
                  stop_reason: nil,
                  error: nil
                }},
               permitted
             )

    assert completed.assigns.answer == "authorized final answer"
    assert completed.assigns.results == %{private: "final row"}
    assert completed.assigns.tool_calls == [%{private: "final tool"}]
    assert {:ok, _} = Settings.persist(key, false, nil, source)

    assert {:ok, denied} =
             IxwayWeb.AskPanel.update(
               %{ask_event: {"question", {:text_delta, " withdrawn"}}},
               completed
             )

    assert denied.assigns.answer == ""
    assert denied.assigns.results == %{}
    assert denied.assigns.page_context == nil
    assert denied.assigns.tool_calls == []

    # Clearing one stale delta must not rebind the still-running task's
    # authority and let its later completion restore the old answer.
    assert {:noreply, late_denied} =
             IxwayWeb.AskPanel.handle_async(
               :ask,
               {:ok, %{answer: "late private answer", results: %{private: "late"}}},
               denied
             )

    assert late_denied.assigns.answer == ""
    assert late_denied.assigns.results == %{}

    assert {:noreply, async_denied} =
             IxwayWeb.AskPanel.handle_async(
               :ask,
               {:ok, %{answer: "late private answer", results: %{private: "late"}}},
               socket
             )

    assert async_denied.assigns.answer == ""
    assert async_denied.assigns.results == %{}
    assert async_denied.assigns.page_context == nil
    assert async_denied.assigns.tool_calls == []
  end

  test "privacy setting publications invalidate a mounted Explore result", ctx do
    key = "query.prose_visible"
    source = preserve_settings([key])
    assert {:ok, _} = Settings.put(key, true, nil, source)
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.user), "/explore")

    view
    |> form("#explore-spec-form", %{"spec" => Jason.encode!(count_spec())})
    |> render_submit()

    assert has_element?(view, "#explore-result")
    assert {:ok, _} = Settings.put(key, false, nil, source)
    assert_redirect(view, "/me")
  end

  test "fresh global reporting mounts use withdrawn privacy gates despite missed cache notifications",
       ctx do
    keys = ~w(insights.individual_level insights.min_group_size insights.individual_narratives)
    source = preserve_settings(keys)

    for {key, value} <- Enum.zip(keys, [true, 1, true]),
        do: assert({:ok, _} = Settings.put(key, value, nil, source))

    user =
      Repo.update!(
        Ecto.Changeset.change(ctx.user, role: "owner", people_read: true, content_read: true)
      )

    conn = log_in_user(ctx.conn, user)
    principal = ctx.ids.principals.ada
    {:ok, permitted, _} = live(conn, "/outputs?principal=#{principal}")
    assert render(permitted) =~ "ixq: add login"

    assert {:ok, _} = Settings.persist("insights.individual_narratives", false, nil, source)
    assert Settings.value!("insights.individual_narratives")
    {:ok, withdrawn, _} = live(conn, "/outputs?principal=#{principal}")
    refute render(withdrawn) =~ "ixq: add login"
    assert has_element?(withdrawn, "#output-#{ctx.ids.output}-title-withheld")

    assert {:ok, _} = Settings.persist("insights.individual_level", false, nil, source)
    assert Settings.value!("insights.individual_level")
    {:ok, workforce, _} = live(conn, "/workforce?principal=#{principal}")
    render_async(workforce)
    assert has_element?(workforce, "#workforce-person-refused")
    assert has_element?(workforce, "#filter-ignored-principal")
    refute has_element?(workforce, "#workforce-identities")
    {:ok, outputs, _} = live(conn, "/outputs?principal=#{principal}")
    assert has_element?(outputs, "#outputs-person-refused")
  end

  defp export_projects(view) do
    [href | _] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a[href*='/explore/export.csv']")
      |> LazyHTML.attribute("href")

    href
    |> URI.parse()
    |> Map.fetch!(:query)
    |> Plug.Conn.Query.decode()
    |> Map.fetch!("projects")
  end

  defp assert_export_stops(ctx, prose, revoke) do
    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "order_by" => [%{"requested_at" => "asc"}]
    }

    conn = ctx.conn |> assign(:current_scope, Access.scope(ctx.user))
    {_adapter, state} = conn.adapter

    conn = %{
      conn
      | adapter: {RevokingAdapter, Map.merge(state, %{revoke: revoke, revoked: false})}
    }

    response = ExploreExportController.csv(conn, %{"spec" => encode(spec), "prose" => prose})
    assert response.status == 200
    assert length(String.split(String.trim(response.resp_body), "\n")) == 2
    {_adapter, state} = response.adapter
    assert state.revoked
  end
end
