defmodule IxwayWeb.AskDrawerLiveTest do
  @moduledoc """
  Ask's every-page drawer (ADR-0141), by element id: it is on signed-in
  dashboard pages and nowhere else, it reads only the location it is given
  and shows what it derived as chips the asker can take off, and a
  question asked from it carries that context into the loop and the audit
  row. The drawer and `/ask` render one component, and never one id twice.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import IxwayWeb.AskUI, only: [await_question: 1, emit_event: 2]

  alias Ixway.Ask.Config
  alias Ixway.AskQuestions
  alias Ixway.AskStubBackend
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.PlatformAnalytics.{Buffer, Policy, Rollup}
  alias Lemieux.Providers.Scripted

  @query %{"from" => "projects", "aggregate" => [%{"count" => true}]}

  describe "signed in" do
    setup :register_and_log_in_owner

    setup do
      Buffer.reset()
      Settings.put("analytics.local_enabled", false)
      Settings.put("analytics.maintainer_enabled", false)
      original_gateway = Application.get_env(:ixway, Ixway.Gateway)
      original_ask = Application.get_env(:ixway, Ixway.Ask)

      on_exit(fn ->
        Buffer.reset()
        Enum.each(Policy.keys(), &SettingsCache.delete/1)
        Application.put_env(:ixway, Ixway.Gateway, original_gateway)
        Registry.reload()

        if original_ask,
          do: Application.put_env(:ixway, Ixway.Ask, original_ask),
          else: Application.delete_env(:ixway, Ixway.Ask)

        for key <- ~w(ask.enabled ask.model ask.mode query.enabled) do
          :ets.delete(SettingsCache.table(), key)
        end
      end)

      :ok
    end

    test "browser privacy preference also excludes a sticky Ask workflow", %{conn: conn} do
      Settings.put("analytics.local_enabled", true)

      enable!([
        {:tool_call, "run_query", %{"query" => @query}},
        {:text, ["Synthetic excluded answer."]}
      ])

      conn = put_connect_params(conn, %{"analytics_opt_out" => true})
      # LiveViewTest does not copy root connect params into discovered sticky
      # children. Mount its independent connection with the browser params.
      {:ok, drawer, _} =
        live_isolated(conn, IxwayWeb.AskDrawerLive,
          session: %{"user_token" => get_session(conn, :user_token)}
        )

      render_hook(drawer, "open", %{"location" => "/spend"})

      drawer
      |> form("#ask-drawer-form", %{question: "Synthetic excluded question?"})
      |> render_submit()

      await_question(drawer)
      assert has_element?(drawer, "#ask-drawer-status", "answered")
      Buffer.flush()
      assert Ixway.Repo.all(Rollup) == []
    end

    test "a dashboard page carries the opener and the drawer, which reads nothing until opened",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, ~s(#search-ask-open[aria-label="Search / Ask"]))
      assert drawer = find_live_child(view, "ask-drawer-live")
      assert has_element?(drawer, "#ask-drawer")
      refute has_element?(drawer, "#ask-drawer[data-open]")
      refute has_element?(drawer, "#ask-drawer-panel")
    end

    test "a newly opened drawer names disabled queries and withholds the Ask form", %{conn: conn} do
      enable!([])
      assert {:ok, _} = Settings.put("query.enabled", false)
      {:ok, view, _} = live(conn, ~p"/spend")
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/spend"})
      refute has_element?(drawer, "#ask-drawer-form")

      assert has_element?(
               drawer,
               "#ask-drawer-disabled",
               "Data Explorer and the query API are off"
             )

      assert has_element?(
               drawer,
               ~s(#ask-drawer-setup[href="/configure/intelligence?tab=ask#setting-query-enabled"]),
               "Open query settings"
             )
    end

    test "an unready Ask opens to a way to set it up, not a broken box", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      drawer = find_live_child(view, "ask-drawer-live")

      render_hook(drawer, "open", %{"location" => "/spend"})

      assert has_element?(drawer, "#ask-drawer[data-open]")
      assert has_element?(drawer, ~s(#ask-drawer-setup[href="/configure/intelligence?tab=ask"]))
      refute has_element?(drawer, "#ask-drawer-form")
    end

    test "an empty gateway offers static setup help without enabling Ask or issuing a key", %{
      conn: conn
    } do
      Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], intents: [])
      Registry.reload()
      before_keys = length(Keys.list_keys())
      before_questions = Ixway.Repo.aggregate(AskQuestions.Question, :count)

      {:ok, view, _html} = live(conn, ~p"/fleet")
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/fleet"})

      assert has_element?(drawer, "#ask-drawer-onboarding", "Set up this gateway")

      assert has_element?(
               drawer,
               ~s(#ask-drawer-onboarding-backend[href="/configure/providers?new=provider&tab=cloud"])
             )

      assert has_element?(drawer, ~s(#ask-drawer-onboarding-key[href="/me/keys/connect"]))
      assert has_element?(drawer, "#ask-drawer-onboarding", "Use No authentication only")
      refute has_element?(drawer, "#ask-drawer-form")
      assert {:off, _} = Config.resolve()
      assert length(Keys.list_keys()) == before_keys
      assert Ixway.Repo.aggregate(AskQuestions.Question, :count) == before_questions
    end

    test "a scoped Member receives no administrative Ask drawer or setup links", %{conn: conn} do
      member =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "member",
          people_read: false,
          content_read: false
        })

      {:ok, view, _html} = live(log_in_user(conn, member), ~p"/workspace")
      assert is_nil(find_live_child(view, "ask-drawer-live"))
      refute has_element?(view, ~s(#search-ask-open[aria-label="Search / Ask"]))
      refute has_element?(view, "#ask-drawer-onboarding")
    end

    test "opening derives the page context from the location and shows it as chips", %{
      conn: conn
    } do
      enable!([])
      {:ok, view, _html} = live(conn, ~p"/spend")
      drawer = find_live_child(view, "ask-drawer-live")

      render_hook(drawer, "open", %{"location" => "/spend?model=opus&bogus=1"})

      assert has_element?(drawer, "#ask-drawer-form")
      assert has_element?(drawer, ~s(#ask-drawer-question[phx-hook="SubmitShortcut"]))
      assert has_element?(drawer, "#ask-drawer-context-page", "Spend")
      assert has_element?(drawer, "#ask-drawer-context-window")
      assert has_element?(drawer, "#ask-drawer-context-filter-0", "opus")
      assert has_element?(drawer, "#ask-drawer-context-ignored", "bogus")

      drawer |> element("#ask-drawer-context-filter-0 button") |> render_click()
      refute has_element?(drawer, "#ask-drawer-context-filter-0")

      # A navigation re-reads the location: a new page, a fresh context.
      render_hook(drawer, "location", %{"location" => "/sessions"})
      assert has_element?(drawer, "#ask-drawer-context-page", "Sessions")
      refute has_element?(drawer, "#ask-drawer-context-ignored")

      drawer |> element("#ask-drawer-close") |> render_click()
      refute has_element?(drawer, "#ask-drawer[data-open]")
    end

    test "Ask floats over the page as a labelled nonmodal dialog",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/spend"})

      assert has_element?(
               drawer,
               ~s(aside#ask-drawer[data-open][aria-labelledby="ask-drawer-title"])
             )

      refute has_element?(drawer, ".drawer-overlay")

      assert has_element?(
               drawer,
               "#ask-drawer.tayori-panel[role=dialog][aria-modal=false][phx-click-away=close]"
             )

      refute render(drawer) =~ "drawer-overlay"

      # The underlying page and its navigation stay mounted.
      assert has_element?(view, "#nav-sidebar")
      assert has_element?(view, "#page-column")

      # Closing hands focus back to the button that opened it.
      assert render(element(drawer, "#ask-drawer-close")) =~ "#search-ask-open"
      drawer |> element("#ask-drawer-close") |> render_click()
      refute has_element?(drawer, "#ask-drawer[data-open]")
    end

    test "the context follows a filter patch and a live navigation while the panel stays open",
         %{conn: conn} do
      enable!([])
      {:ok, view, _html} = live(conn, ~p"/spend?model=opus")
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/spend?model=opus"})
      assert has_element?(drawer, "#ask-drawer-context-filter-0", "opus")

      # A filter change on the page is a patch; the hook reports the new
      # address on phx:navigate, and the chips follow.
      render_patch(view, ~p"/spend?model=haiku")
      render_hook(drawer, "location", %{"location" => "/spend?model=haiku"})
      assert has_element?(drawer, "#ask-drawer-context-filter-0", "haiku")
      refute has_element?(drawer, "#ask-drawer-context-filter-0", "opus")
      assert has_element?(drawer, "#ask-drawer[data-open]")

      # A live navigation is a phx:navigate too. LiveViewTest cannot carry a
      # nested LiveView across `live_redirect` (it re-mounts the page from
      # its HTML, child and all), so the panel's survival is the browser's
      # sticky mount; what the panel does with the new address is this.
      render_hook(drawer, "location", %{"location" => "/sessions"})
      assert has_element?(drawer, "#ask-drawer-context-page", "Sessions")
      refute has_element?(drawer, "#ask-drawer-context-filter-0", "haiku")
      assert has_element?(drawer, "#ask-drawer[data-open]")
    end

    test "a partial terminal drawer answer is retained without tool-phase narration", %{
      conn: conn,
      user: user
    } do
      enable!([
        {:tool_call, "run_query", %{"query" => @query}, text: "A tool-phase status sentence."},
        {:stop, "max_tokens", ["Partial drawer result."]}
      ])

      {:ok, view, _} = live(conn, ~p"/spend")
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/spend"})
      drawer |> form("#ask-drawer-form", %{question: "Count projects"}) |> render_submit()
      await_question(drawer)
      assert has_element?(drawer, "#ask-drawer-status", "max tokens")
      assert has_element?(drawer, "#ask-drawer-answer", "Partial drawer result.")
      refute has_element?(drawer, "#ask-drawer-answer", "A tool-phase status sentence.")

      assert [%{outcome: "max_tokens", answer_text: "Partial drawer result."}] =
               AskQuestions.recent(user.id)
    end

    test "a delayed model response stays running until its answer and audit are complete", %{
      conn: conn,
      user: user
    } do
      owner = self()

      enable!([
        {:tool_call, "run_query", %{"query" => @query},
         text: "I will inspect the projects before answering."},
        fn _request ->
          send(owner, {:answer_ready, self()})

          receive do
            :release_answer -> {:delayed, 1_100, {:text, ["A delayed grounded answer."]}}
          after
            5_000 -> {:error, :fixture_not_released}
          end
        end
      ])

      {:ok, view, _} = live(conn, ~p"/spend")
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/spend"})
      drawer |> form("#ask-drawer-form", %{question: "Count the projects."}) |> render_submit()
      assert_receive {:answer_ready, provider_task}, 5_000
      assert has_element?(drawer, "#ask-drawer-status", "Preparing answer")

      assert drawer
             |> element("#ask-drawer-answer")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.text()
             |> String.trim() == ""

      refute has_element?(
               drawer,
               "#ask-drawer-answer",
               "I will inspect the projects before answering."
             )

      refute has_element?(drawer, "#ask-drawer-answer", "A delayed grounded answer.")
      assert has_element?(drawer, "#ask-drawer-status[role=status][aria-live=polite]")
      emit_event(drawer, {:tool_call, %{index: 101, name: "read_docs", args: %{}}})
      assert has_element?(drawer, "#ask-drawer-status", "Reading documentation")

      emit_event(
        drawer,
        {:tool_result, %{index: 101, ok: false, error: "Temporary documentation error"}}
      )

      assert has_element?(drawer, "#ask-drawer-status", "Preparing answer")

      assert has_element?(
               drawer,
               "details[data-ask-details] #ask-drawer-query-101",
               "Temporary documentation error"
             )

      refute has_element?(drawer, "#ask-drawer-answer", "Temporary documentation error")

      assert AskQuestions.recent(user.id) == []

      # Model latency is deliberate fault injection, not a synchronization sleep.
      # Even a healthy answer can legitimately outlive the old one-second wait.
      send(provider_task, :release_answer)
      await_question(drawer)

      assert has_element?(drawer, "#ask-drawer-status", "answered")
      assert has_element?(drawer, "#ask-drawer-answer", "A delayed grounded answer.")

      refute has_element?(
               drawer,
               "#ask-drawer-answer",
               "I will inspect the projects before answering."
             )

      assert has_element?(
               drawer,
               "details[data-ask-details]:not([open]) > summary",
               "Ask Details"
             )

      assert has_element?(drawer, "details[data-ask-details] #ask-drawer-query-1")
      refute has_element?(drawer, "details[data-ask-details] #ask-drawer-answer")
      refute has_element?(drawer, "#ask-drawer-cost")
      refute has_element?(drawer, "#ask-drawer-tokens")
      refute render(drawer) =~ "This question"
      refute render(drawer) =~ "Queries and docs"
      refute has_element?(drawer, "#ask-status")
      assert [row] = AskQuestions.recent(user.id)
      assert row.outcome == "answered"
      assert row.tool_calls["page_context"]["page"] == "Spend"

      [previous_details] =
        drawer
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("details[data-ask-details]")
        |> LazyHTML.attribute("id")

      drawer |> form("#ask-drawer-form", %{question: "A new question"}) |> render_submit()
      refute has_element?(drawer, "details##{previous_details}")
      assert has_element?(drawer, "details[data-ask-details]:not([open])")
      await_question(drawer)
    end

    test "a question asked from the drawer carries the kept context to the model and the audit row",
         %{conn: conn, user: user} do
      provider =
        enable!([{:tool_call, "run_query", %{"query" => @query}}, {:text, ["One or more."]}])

      {:ok, view, _html} = live(conn, ~p"/spend")
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/spend?model=opus"})

      drawer
      |> form("#ask-drawer-form", %{"question" => "Why is this so high?"})
      |> render_submit()

      await_question(drawer)

      assert has_element?(drawer, "#ask-drawer-answer", "One or more.")
      assert has_element?(drawer, "#ask-drawer-asked-with", "Spend")

      [first | _] = Scripted.requests(provider)

      context =
        Enum.find(
          first.entries,
          &(&1.type == :tool_result and &1.payload["name"] == "page_context")
        )

      assert %{"page" => "Spend", "where" => where} = Jason.decode!(context.payload["output"])
      assert where == %{"and" => [%{"model" => %{"eq" => "opus"}}]}

      assert [row] = AskQuestions.recent(user.id)
      assert row.tool_calls["page_context"]["page"] == "Spend"
      assert row.tool_calls["page_context"]["route"] == "/spend"
    end

    test "on a Configure page the model is told the area, tab and the guide's sections for it",
         %{conn: conn} do
      provider =
        enable!([
          {:tool_call, "read_docs", %{"section" => "routing-policy#locked-defaults"}},
          {:text, ["A locked default wins (docs:routing-policy#locked-defaults)."]}
        ])

      {:ok, view, _html} = live(conn, ~p"/configure/routing?tab=policy")
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/configure/routing?tab=policy"})

      assert has_element?(drawer, "#ask-drawer-context-page", "Routing Policy")
      refute has_element?(drawer, "#ask-drawer-context-ignored")

      drawer
      |> form("#ask-drawer-form", %{"question" => "What does locking a default do?"})
      |> render_submit()

      await_question(drawer)

      [first | _] = Scripted.requests(provider)

      context =
        Enum.find(
          first.entries,
          &(&1.type == :tool_result and &1.payload["name"] == "page_context")
        )

      payload = Jason.decode!(context.payload["output"])
      assert payload["area"] == "routing"
      assert payload["tab"] == "policy"
      assert "routing-policy#locked-defaults" in payload["doc_sections"]

      assert has_element?(
               drawer,
               ~s|#ask-drawer-answer a[href="/docs/routing-policy#locked-defaults"]|
             )
    end

    test "privacy withdrawal discards the drawer answer while its policy editor stays usable", %{
      conn: conn
    } do
      key = "query.prose_visible"
      cached = :ets.lookup(SettingsCache.table(), key)

      on_exit(fn ->
        :ets.delete(SettingsCache.table(), key)
        Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
      end)

      assert {:ok, _} = Settings.put(key, true)
      enable!([{:tool_call, "run_query", %{"query" => @query}}, {:text, ["Retained answer."]}])

      {:ok, view, _html} =
        live(
          log_in_user(conn, Ixway.AccountsFixtures.user_fixture(%{role: "owner"})),
          ~p"/configure/data"
        )

      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/configure/data"})

      drawer
      |> form("#ask-drawer-form", %{"question" => "How many projects are configured?"})
      |> render_submit()

      await_question(drawer)
      assert has_element?(drawer, "#ask-drawer-answer", "Retained answer.")
      assert {:ok, _} = Settings.put(key, false)
      refute has_element?(drawer, "#ask-drawer-answer")
      refute has_element?(drawer, "#ask-drawer[data-open]")
      assert has_element?(view, "#enterprise-posture")
      assert Process.alive?(view.pid)

      enable!([
        {:tool_call, "run_query", %{"query" => @query}},
        {:text, ["Fresh policy answer."]}
      ])

      render_hook(drawer, "open", %{"location" => "/configure/data"})
      assert has_element?(drawer, "#ask-drawer-form")
      refute has_element?(drawer, "#ask-drawer-answer", "Retained answer.")

      drawer
      |> form("#ask-drawer-form", %{"question" => "Count the configured projects again."})
      |> render_submit()

      await_question(drawer)
      assert has_element?(drawer, "#ask-drawer-answer", "Fresh policy answer.")
      refute has_element?(drawer, "#ask-drawer-answer", "Retained answer.")
    end

    test "on /ask the page panel and the drawer share a document and never an id", %{conn: conn} do
      enable!([])
      {:ok, view, _html} = live(conn, ~p"/ask")

      assert has_element?(view, ~s(#search-ask-open[aria-label="Search / Ask"]))
      drawer = find_live_child(view, "ask-drawer-live")
      render_hook(drawer, "open", %{"location" => "/ask"})

      html = render(view)
      assert html =~ ~s(id="ask-form")
      assert html =~ ~s(id="ask-drawer-form")

      ids = Regex.scan(~r/\sid="([^"]+)"/, html) |> Enum.map(&List.last/1)
      assert ids -- Enum.uniq(ids) == []
    end
  end

  @tag :regression
  test "the drawer reconnects empty without a current session", %{conn: conn} do
    user = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})
    token = Ixway.Accounts.generate_user_session_token(user)

    from(t in Ixway.Accounts.UserToken, where: t.token == ^token)
    |> Ixway.Repo.update_all(set: [expires_at: DateTime.utc_now(:second)])

    for session <- [%{}, %{"user_token" => token}] do
      assert {:ok, drawer, _html} = live_isolated(conn, IxwayWeb.AskDrawerLive, session: session)
      render_hook(drawer, "open", %{"location" => "/me"})
      refute has_element?(drawer, "#ask-drawer")
    end
  end

  test "an anonymous visitor gets no drawer, on the login page or anywhere", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/spend")

    {:ok, view, html} = live(conn, ~p"/users/log-in")
    refute html =~ "ask-drawer"
    refute find_live_child(view, "ask-drawer-live")
  end

  defp enable!(script) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "ask-drawer-backend",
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

    {:ok, _} = Settings.put("ask.enabled", true, nil, "test")
    {:ok, _} = Settings.put("ask.model", "ask-stub-model", nil, "test")
    {:ok, _} = Settings.put("ask.mode", "tools", nil, "test")

    {:ok, key, _token} =
      Keys.create_key(%{name: "ask-drawer-#{System.unique_integer([:positive])}", role: "ask"})

    on_exit(fn -> Keys.revoke_key(key.name) end)

    provider = AskStubBackend.provider(script)
    Application.put_env(:ixway, Ixway.Ask, provider: provider)
    provider
  end
end
