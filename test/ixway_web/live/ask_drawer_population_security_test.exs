defmodule IxwayWeb.AskDrawerPopulationSecurityTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest
  import IxwayWeb.AskUI, only: [await_question: 1]

  alias Ixway.Access
  alias Ixway.Accounts
  alias Ixway.Accounts.{AccessGrant, UserToken}
  alias Ixway.Ask.Tools
  alias Ixway.AskStubBackend
  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Query.Scope
  alias Ixway.Repo
  alias IxwayWeb.{AccessPolicy, AskDrawerLive, AskPanel}
  alias Phoenix.LiveView.{Diff, Lifecycle, Utils}

  setup %{conn: conn} do
    owner = user_fixture(%{role: "owner"})
    project = create_project!()

    grant =
      Repo.insert!(%AccessGrant{user_id: owner.id, project_id: project.id, role: "member"})

    %{conn: log_in_user(conn, owner), owner: owner, grant: grant}
  end

  test "checked creation clears the sticky panel and reopening binds the current population",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/configure/access?tab=projects")
    drawer = find_live_child(view, "ask-drawer-live")
    open(drawer)
    previous = assigns(drawer).authorization_read_scope
    assert has_element?(drawer, "#ask-drawer-panel")
    assert panel_assigns(drawer).scope.projects == previous.projects

    slug = "drawer-created-#{System.unique_integer([:positive])}"

    view |> element("#projects-new") |> render_click()

    view
    |> form("#projects-new-form", project: %{name: "Drawer project", slug: slug})
    |> render_submit()

    project = Repo.get_by!(Project, slug: slug)
    assert project.id not in previous.projects
    refute Scope.current?(previous)
    send(drawer.pid, :authorization_refresh)
    assert render(drawer) != ""
    assert Process.alive?(view.pid)
    assert find_live_child(view, "ask-drawer-live").pid == drawer.pid
    assert_closed(drawer)
    assert project.id in assigns(drawer).authorization_read_scope.projects
    assert Scope.current?(assigns(drawer).authorization_read_scope)

    open(drawer)
    assert has_element?(drawer, "#ask-drawer-panel")
    assert project.id in panel_assigns(drawer).scope.projects
    assert Scope.current?(panel_assigns(drawer).scope)
    assert panel_assigns(drawer).answer == ""
    assert panel_assigns(drawer).question_id == nil
  end

  test "an unchanged population keeps an open panel and its binding", ctx do
    drawer = isolated_drawer(ctx.conn)
    open(drawer)
    previous = panel_assigns(drawer).scope
    assert is_binary(render_hook(drawer, "location", %{"location" => "/sessions"}))
    assert has_element?(drawer, "#ask-drawer[data-open]")
    assert has_element?(drawer, "#ask-drawer-panel")
    assert panel_assigns(drawer).scope == previous
  end

  for change <- [:population, :privacy, :population_and_privacy] do
    @drawer_change change

    test "a direct open after #{@drawer_change} immediately opens a fresh panel without its held answer",
         ctx do
      enable_ask!()
      assert {:ok, _} = Settings.persist("ask.include_content", true, nil, "test")
      drawer = isolated_drawer(ctx.conn)
      open(drawer)

      drawer
      |> form("#ask-drawer-form", %{"question" => "Describe this page."})
      |> render_submit()

      await_question(drawer)
      assert has_element?(drawer, "#ask-drawer-answer", "Private held answer.")
      previous = panel_assigns(drawer).question_scope
      question_id = panel_assigns(drawer).question_id
      component_id = assigns(drawer).ask_panel_id
      assert is_binary(question_id)
      render_hook(drawer, "close", %{})
      open(drawer)
      assert panel_assigns(drawer).question_id == question_id
      assert panel_assigns(drawer).answer == "Private held answer."
      assert assigns(drawer).ask_panel_id == component_id
      render_hook(drawer, "close", %{})
      assert has_element?(drawer, "#ask-drawer-panel")
      assert has_element?(drawer, "#ask-drawer-answer", "Private held answer.")
      change_drawer_authority(@drawer_change)

      # This is the first callback after the changed authority. The same
      # rendered DOM id must hold a fresh server component immediately.
      assert is_binary(open(drawer))
      assert has_element?(drawer, "#ask-drawer[data-open]")
      assert has_element?(drawer, "#ask-drawer-panel")
      assert assigns(drawer).ask_panel_id != component_id
      assert panel_assigns(drawer).answer == ""
      assert panel_assigns(drawer).question_id == nil
      refute render(drawer) =~ "Private held answer."
      refute Scope.current_read?(previous)

      late_delta(drawer, component_id, question_id)
      assert has_element?(drawer, "#ask-drawer[data-open]")
      assert panel_assigns(drawer).answer == ""
      refute render(drawer) =~ "Late private answer."
      open(drawer)
      assert has_element?(drawer, "#ask-drawer[data-open]")
      assert has_element?(drawer, "#ask-drawer-panel")
      assert panel_assigns(drawer).answer == ""
      assert panel_assigns(drawer).question_id == nil
      assert Scope.current_read?(panel_assigns(drawer).scope)
      late_delta(drawer, component_id, question_id)
      assert panel_assigns(drawer).answer == ""

      if @drawer_change in [:privacy, :population_and_privacy],
        do: refute(panel_assigns(drawer).scope.read_policy["ask.include_content"])
    end
  end

  test "back-to-back forged opens cannot reuse a held component without client deletion acknowledgement",
       ctx do
    enable_ask!()
    assert {:ok, _} = Settings.persist("ask.include_content", true, nil, "test")
    drawer = isolated_drawer(ctx.conn)
    open(drawer)

    drawer
    |> form("#ask-drawer-form", %{"question" => "Describe this page."})
    |> render_submit()

    await_question(drawer)
    assert has_element?(drawer, "#ask-drawer-answer", "Private held answer.")
    state = :sys.get_state(drawer.pid)
    old_id = state.socket.assigns.ask_panel_id
    {old_components, _, _} = state.components
    {old_cid, old_panel} = component(old_components, old_id)
    old_question_id = old_panel.question_id
    change_drawer_authority(:population_and_privacy)

    # Invoke the installed server hook and renderer twice while retaining the
    # component map: no client cids_will_destroy/cids_destroyed arrives.
    params = %{"location" => "/workspace"}
    assert {:cont, checked} = Lifecycle.handle_event("open", params, state.socket)
    assert {:noreply, first_open} = AskDrawerLive.handle_event("open", params, checked)

    {_, prints, kept_components} =
      Diff.render(
        first_open,
        AskDrawerLive.render(first_open.assigns),
        state.fingerprints,
        state.components
      )

    {kept, _, _} = kept_components
    assert {^old_cid, retained} = component(kept, old_id)
    assert retained.answer == "Private held answer."

    assert {:cont, current} =
             Lifecycle.handle_event("open", params, Utils.clear_changed(first_open))

    assert {:noreply, reopened} = AskDrawerLive.handle_event("open", params, current)
    assert reopened.assigns.ask_panel_id != old_id

    {_, _, new_components} =
      Diff.render(reopened, AskDrawerLive.render(reopened.assigns), prints, kept_components)

    {all, _, _} = new_components
    assert {^old_cid, _} = component(all, old_id)
    {new_cid, fresh} = component(all, reopened.assigns.ask_panel_id)
    assert new_cid != old_cid
    assert fresh.answer == ""
    assert fresh.question_id == nil
    assert fresh.dom_id == "ask-drawer-panel"
    assert Scope.current_read?(fresh.scope)
    refute Scope.current_read?(old_panel.question_scope)
    refute fresh.scope.read_policy["ask.include_content"]

    assert {_, delivered_components} =
             Diff.update_component(
               reopened,
               new_components,
               {{AskPanel, old_id},
                %{id: old_id, ask_event: {old_question_id, {:text_delta, "Late private answer."}}}}
             )

    {delivered, _, _} = delivered_components
    assert {^new_cid, still_fresh} = component(delivered, reopened.assigns.ask_panel_id)
    assert still_fresh.answer == ""
    assert still_fresh.question_id == nil
    assert {^old_cid, refused} = component(delivered, old_id)
    assert refused.answer == ""
    assert refused.question_scope == old_panel.question_scope
  end

  for {label, change} <- [
        {"role even when the replacement role can read the dashboard", %{role: "operator"}},
        {"account version", %{access_version: 2}},
        {"confirmation", %{confirmed_at: nil}},
        {"content disclosure", %{content_read: false}},
        {"self-content authority", %{self_content: true}},
        {"account suspension", %{status: "suspended"}}
      ] do
    @change change

    test "new projects cannot rebind a changed #{label}", ctx do
      drawer = isolated_drawer(ctx.conn)
      open(drawer)
      create_project!()
      Repo.update!(Ecto.Changeset.change(ctx.owner, @change))
      render_hook(drawer, "location", %{"location" => "/workspace"})
      assert_inert(drawer)
    end
  end

  for action <- [:delete, :change_role] do
    @grant_action action

    test "new projects cannot rebind after an otherwise redundant owner grant #{@grant_action}",
         ctx do
      drawer = isolated_drawer(ctx.conn)
      open(drawer)
      create_project!()
      change_grant(ctx.grant, @grant_action)
      assert AccessPolicy.full_dashboard?(Access.scope(ctx.owner))
      render_hook(drawer, "location", %{"location" => "/workspace"})
      assert_inert(drawer)
    end
  end

  for field <- [:authenticated_method, :authenticated_at, :mfa_verified_at] do
    @proof_field field

    test "new projects cannot rebind a changed persisted #{@proof_field}", ctx do
      drawer = isolated_drawer(ctx.conn)
      open(drawer)

      # Hold the subscriber until both primary changes are visible. The test
      # needs an unadopted population when the changed proof is checked.
      :ok = :sys.suspend(drawer.pid)

      try do
        create_project!()
        token = get_session(ctx.conn, :user_token)

        proof =
          Repo.one!(from(t in UserToken, where: t.token == ^token and t.context == "session"))

        replacement = changed_proof(@proof_field, proof)
        assert Map.fetch!(proof, @proof_field) != replacement

        assert {1, nil} =
                 Repo.update_all(
                   from(t in UserToken, where: t.token == ^token and t.context == "session"),
                   set: [{@proof_field, replacement}]
                 )

        {browser_user, _} = Accounts.get_user_by_session_token(token)
        assert AccessPolicy.full_dashboard?(Access.scope(browser_user))
      after
        :ok = :sys.resume(drawer.pid)
      end

      render_hook(drawer, "location", %{"location" => "/workspace"})
      assert_inert(drawer)
    end
  end

  test "new projects cannot revive a revoked browser session", ctx do
    drawer = isolated_drawer(ctx.conn)
    open(drawer)
    create_project!()
    Accounts.delete_user_session_token(get_session(ctx.conn, :user_token))
    render_hook(drawer, "location", %{"location" => "/workspace"})
    assert_inert(drawer)
  end

  test "simultaneous consent withdrawal clears the panel and refuses old and fresh content delivery",
       ctx do
    assert {:ok, _} = Settings.persist("ask.include_content", true, nil, "test")
    drawer = isolated_drawer(ctx.conn)
    open(drawer)
    previous = assigns(drawer).authorization_read_scope
    held = held_question(previous)

    assert {:ok, permitted} =
             AskPanel.update(%{ask_event: {"held-question", {:text_delta, " allowed"}}}, held)

    assert permitted.assigns.answer == "held private answer"
    assert permitted.assigns.activity == "Preparing response"

    assert {:noreply, completed} =
             AskPanel.handle_async(
               :ask,
               {:ok,
                %{
                  outcome: "answered",
                  answer: "authorized final drawer answer",
                  results: %{private: "final row"},
                  tool_calls: [%{private: "final tool"}],
                  cost: %{},
                  stop_reason: nil,
                  error: nil
                }},
               permitted
             )

    assert completed.assigns.answer == "authorized final drawer answer"
    assert completed.assigns.results == %{private: "final row"}
    assert completed.assigns.tool_calls == [%{private: "final tool"}]
    create_project!()
    assert {:ok, _} = Settings.persist("ask.include_content", false, nil, "test")
    assert is_binary(render_hook(drawer, "location", %{"location" => "/workspace"}))
    assert_closed(drawer)
    refute Scope.current_read?(previous)

    assert {:ok, denied} =
             AskPanel.update(
               %{ask_event: {"held-question", {:text_delta, " late private answer"}}},
               completed
             )

    assert denied.assigns.answer == ""
    assert denied.assigns.results == %{}
    assert denied.assigns.tool_calls == []
    assert denied.assigns.page_context == nil
    assert denied.assigns.question_scope == previous

    assert {:error, "Your access changed. Start a new question.", _} =
             Tools.execute(:get_content, %{"entity" => "turns", "id" => Ecto.UUID.generate()}, %{
               scope: previous,
               now: DateTime.utc_now()
             })

    open(drawer)
    current = panel_assigns(drawer).scope
    assert Scope.current_read?(current)
    refute current.read_policy["ask.include_content"]

    assert {:error, message, _} =
             Tools.execute(:get_content, %{"entity" => "turns", "id" => Ecto.UUID.generate()}, %{
               scope: current,
               now: DateTime.utc_now()
             })

    assert message =~ "operator has not allowed Ask to read it"
    assert panel_assigns(drawer).answer == ""
  end

  defp isolated_drawer(conn) do
    {:ok, drawer, _} =
      live_isolated(conn, AskDrawerLive,
        session: %{"user_token" => get_session(conn, :user_token)}
      )

    drawer
  end

  defp open(drawer),
    do: render_hook(drawer, "open", %{"location" => "/workspace"})

  defp assert_closed(drawer) do
    refute has_element?(drawer, "#ask-drawer[data-open]")
    refute has_element?(drawer, "#ask-drawer-panel")
    assert assigns(drawer).location == nil
    refute assigns(drawer).opened
  end

  defp assert_inert(drawer) do
    open(drawer)
    assert_closed(drawer)
    refute has_element?(drawer, "#ask-drawer")
    assert %{current_scope: nil, user: nil, context: nil} = assigns(drawer)
  end

  defp create_project! do
    {:ok, project} =
      Execution.create_project(Access.deployment_operator(), %{
        name: "Drawer population",
        slug: "drawer-population-#{System.unique_integer([:positive])}"
      })

    project
  end

  defp assigns(drawer), do: :sys.get_state(drawer.pid).socket.assigns

  defp panel_assigns(drawer) do
    {components, _, _} = :sys.get_state(drawer.pid).components
    {_cid, panel} = component(components, assigns(drawer).ask_panel_id)
    panel
  end

  defp component(components, id) do
    Enum.find_value(components, fn
      {cid, {AskPanel, ^id, assigns, _, _}} -> {cid, assigns}
      _ -> nil
    end)
  end

  defp change_grant(grant, :delete), do: Repo.delete!(grant)

  defp change_grant(grant, :change_role),
    do: Repo.update!(Ecto.Changeset.change(grant, role: "analyst"))

  defp changed_proof(:authenticated_method, _proof), do: "magic_link"

  # Relative to the saved proof, this always changes the value even when
  # fixture setup and the event cross a wall-clock second boundary.
  defp changed_proof(:authenticated_at, proof),
    do: DateTime.add(proof.authenticated_at, -1, :second)

  defp changed_proof(:mfa_verified_at, _proof), do: nil

  defp change_drawer_authority(change) do
    if change in [:population, :population_and_privacy], do: create_project!()

    if change in [:privacy, :population_and_privacy],
      do: assert({:ok, _} = Settings.persist("ask.include_content", false, nil, "test"))
  end

  defp late_delta(drawer, component_id, question_id) do
    Phoenix.LiveView.send_update(drawer.pid, AskPanel,
      id: component_id,
      ask_event: {question_id, {:text_delta, "Late private answer."}}
    )

    render(drawer)
  end

  defp enable_ask! do
    original_gateway = Application.get_env(:ixway, Ixway.Gateway)
    original_ask = Application.get_env(:ixway, Ixway.Ask)

    cached =
      Map.new(~w(ask.enabled ask.model ask.mode), fn key ->
        {key, :ets.lookup(SettingsCache.table(), key)}
      end)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original_gateway)
      Registry.reload()

      if original_ask,
        do: Application.put_env(:ixway, Ixway.Ask, original_ask),
        else: Application.delete_env(:ixway, Ixway.Ask)

      Enum.each(cached, fn {key, rows} ->
        :ets.delete(SettingsCache.table(), key)
        Enum.each(rows, &:ets.insert(SettingsCache.table(), &1))
      end)
    end)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "ask-drawer-population-backend",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["ask-stub-model"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()
    assert {:ok, _} = Settings.put("ask.enabled", true, nil, "test")
    assert {:ok, _} = Settings.put("ask.model", "ask-stub-model", nil, "test")
    assert {:ok, _} = Settings.put("ask.mode", "tools", nil, "test")

    {:ok, key, _token} =
      Keys.create_key(%{name: "drawer-reset-#{System.unique_integer([:positive])}", role: "ask"})

    on_exit(fn -> Keys.revoke_key(key.name) end)

    Application.put_env(:ixway, Ixway.Ask,
      provider: AskStubBackend.provider([{:text, ["Private held answer."]}])
    )
  end

  defp held_question(scope) do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        scope: scope,
        question_scope: scope,
        question_id: "held-question",
        status: :running,
        user_id: nil,
        usage_started_at: System.monotonic_time(:millisecond),
        answer: "held private answer",
        results: %{private: "row"},
        page_context: %{private: "page"},
        tool_calls: [%{private: "tool"}],
        recent: []
      }
    }
  end
end
