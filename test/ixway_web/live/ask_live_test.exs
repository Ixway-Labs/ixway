defmodule IxwayWeb.AskLiveTest do
  @moduledoc """
  `/ask` by element id: the disabled state with its reason and consent
  copy, a completed answer from the scripted stub, the inline table and
  citation for a real run_query, re-run and the configured ceiling, the
  ungrounded warning in front of an answer no query stands behind, and the
  nav entry.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import IxwayWeb.AskUI, only: [await_question: 1, emit_event: 2]

  alias Ixway.AskQuestions
  alias Ixway.AskStubBackend
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.PlatformAnalytics.{Buffer, Policy, Rollup}
  alias Ixway.Pricing.Table
  alias Ixway.Repo

  setup :register_and_log_in_user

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

      for key <-
            ~w(ask.enabled ask.model ask.mode ask.max_cost_usd_per_question ask.include_content ask.max_iterations query.enabled) do
        :ets.delete(SettingsCache.table(), key)
      end
    end)

    :ok
  end

  test "terminal Ask outcomes are counted once without retaining question or answer", %{
    conn: conn
  } do
    Settings.put("analytics.local_enabled", true)

    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}}},
      {:text, ["Synthetic measurement answer."]}
    ])

    {:ok, view, _} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{question: "Synthetic measurement question?"}) |> render_submit()
    await_question(view)
    assert has_element?(view, "#ask-status", "answered")
    Buffer.flush()
    assert [%{feature: "ask_question", outcome: "success", count: 1} = row] = Repo.all(Rollup)
    refute inspect(row) =~ "Synthetic measurement"
  end

  test "Ask failures become terminal failure measurements", %{conn: conn} do
    Settings.put("analytics.local_enabled", true)
    enable!([{:error, :timeout}])
    {:ok, view, _} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{question: "Synthetic failure?"}) |> render_submit()
    await_question(view)
    Buffer.flush()
    assert [%{feature: "ask_question", outcome: "failed", count: 1}] = Repo.all(Rollup)
  end

  test "cancelling Ask records cancellation without publishing pending narration", %{
    conn: conn,
    user: user
  } do
    Settings.put("analytics.local_enabled", true)
    owner = self()

    enable!([
      fn _request ->
        send(owner, :measurement_ask_started)

        receive do
          :finish -> {:text, ["Completed."]}
        after
          5_000 -> {:error, :timeout}
        end
      end
    ])

    {:ok, view, _} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{question: "Synthetic cancelled question?"}) |> render_submit()
    assert_receive :measurement_ask_started
    emit_event(view, {:text_delta, "I am still planning a query."})
    refute has_element?(view, "#ask-answer", "I am still planning a query.")
    view |> element("#ask-cancel") |> render_click()
    await_question(view)
    assert has_element?(view, "#ask-status", "cancelled")
    refute has_element?(view, "#ask-answer", "I am still planning a query.")
    assert [%{outcome: "cancelled", answer_text: nil}] = AskQuestions.recent(user.id)
    emit_event(view, {:text_delta, "Late discarded narration."})
    assert has_element?(view, "#ask-status", "cancelled")
    refute has_element?(view, "#ask-answer", "Late discarded narration.")
    Buffer.flush()
    assert [%{feature: "ask_question", outcome: "cancelled", count: 1}] = Repo.all(Rollup)
  end

  defp enable!(script, opts \\ []) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "ask-live-backend",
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

    {:ok, _count} =
      Table.put_rows([
        %{
          pattern: "ask-stub-model",
          usage_type: "input",
          usd_per_million: Decimal.new("1000"),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: "ask-stub-model",
          usage_type: "output",
          usd_per_million: Decimal.new("0"),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    {:ok, _} = Settings.put("ask.enabled", true, nil, "test")
    {:ok, _} = Settings.put("ask.model", "ask-stub-model", nil, "test")
    {:ok, _} = Settings.put("ask.mode", Keyword.get(opts, :mode, "auto"), nil, "test")

    {:ok, key, _token} =
      Keys.create_key(%{name: "ask-live-#{System.unique_integer([:positive])}", role: "ask"})

    on_exit(fn -> Keys.revoke_key(key.name) end)

    Application.put_env(:ixway, Ixway.Ask, provider: AskStubBackend.provider(script))
  end

  test "off by default: every prerequisite at once, each linked to its control, no question box",
       %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/ask")

    assert has_element?(view, "#ask-disabled #ask-checklist")

    assert has_element?(
             view,
             ~s(#ask-disabled a[href="/configure/intelligence?tab=ask"]),
             "Open Ask settings"
           )

    for step <- ~w(enabled model key route) do
      assert has_element?(view, ~s(#ask-prereq-#{step}[data-met="false"]))
    end

    assert has_element?(
             view,
             ~s(#ask-prereq-enabled-link[href="/configure/intelligence?tab=ask#setting-ask-enabled"])
           )

    assert has_element?(
             view,
             ~s(#ask-prereq-model-link[href="/configure/intelligence?tab=ask#setting-ask-model"])
           )

    assert has_element?(view, ~s(#ask-prereq-key a[href="/configure/intelligence?tab=ask"]))
    # A route cannot be checked before there is a model to route.
    assert has_element?(view, "#ask-prereq-route", "once a model is chosen")

    # The consent copy is kept, folded away, and no setting key or command
    # is the primary instruction.
    assert render(element(view, "#ask-consent")) =~ "No model is set"
    refute render(element(view, "#ask-checklist")) =~ "ask.enabled"
    refute render(element(view, "#ask-checklist")) =~ "mix ixway"
    refute has_element?(view, "#ask-form")
    assert html =~ ~p"/ask"
  end

  test "the Ask page identifies disabled queries before offering to send a question", %{
    conn: conn
  } do
    enable!([])
    assert {:ok, _} = Settings.put("query.enabled", false)
    {:ok, view, _} = live(conn, ~p"/ask")
    refute has_element?(view, "#ask-form")

    assert has_element?(
             view,
             ~s(#ask-prereq-query-link[href="/configure/intelligence?tab=ask#setting-query-enabled"])
           )
  end

  test "a changed disclosure asks the user to review before using the new settings", %{conn: conn} do
    enable!([])
    {:ok, view, _} = live(conn, ~p"/ask")
    assert {:ok, _} = Settings.put("ask.mode", "single_query")
    view |> form("#ask-form", %{question: "Retain this question?"}) |> render_submit()
    assert has_element?(view, "#ask-configuration-changed", "Review the current disclosure")
    assert has_element?(view, "#ask-configuration-changed", "Mode single_query")
    assert has_element?(view, "#ask-question", "Retain this question?")
    refute has_element?(view, "#ask-cancel")
  end

  test "a model no backend serves links to Intelligence connections", %{conn: conn} do
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    Registry.reload()
    {:ok, _} = Settings.put("ask.model", "ask-unrouted-model", nil, "test")

    {:ok, view, _html} = live(conn, ~p"/ask")

    assert has_element?(view, ~s(#ask-prereq-route[data-met="false"]))

    assert has_element?(
             view,
             ~s(#ask-prereq-route-link[href="/configure/intelligence?tab=connections"]),
             "Open connections"
           )
  end

  test "a missing Ask key sends the operator to the reviewed assignment without issuing a credential",
       %{conn: conn} do
    enable!([{:text, ["unused"]}])
    {:ok, key} = Keys.key_for_role("ask")
    {:ok, _} = Keys.revoke_key(key.name)
    {:ok, view, _} = live(conn, ~p"/ask")
    assert has_element?(view, "#ask-checklist-title", "one more step")
    assert has_element?(view, ~s(#ask-prereq-key-link[href="/configure/intelligence?tab=ask"]))
    assert :error = Keys.key_for_role("ask")
  end

  test "a docs-grounded answer cites the section it read, with a doc badge and its title", %{
    conn: conn
  } do
    title = Ixway.Docs.section("intelligence#ask").title

    enable!([
      {:tool_call, "read_docs", %{"section" => "intelligence#ask"}},
      {:text,
       ["Ask stays off until it has a model (docs:intelligence#ask). ", "See docs:pricing#nope."]}
    ])

    {:ok, view, _html} = live(conn, ~p"/ask")

    view
    |> form("#ask-form", %{"question" => "What does Ask need before it runs?"})
    |> render_submit()

    await_question(view)

    assert render(element(view, "#ask-status")) =~ "answered"
    refute has_element?(view, "#ask-ungrounded")

    # The citation the loop read is a link titled as the section; the one
    # it never read stays the model's text.
    assert has_element?(view, ~s|#ask-answer a[href="/docs/intelligence#ask"]|, title)
    refute has_element?(view, ~s|#ask-answer a[href="/docs/pricing#nope"]|)

    assert has_element?(view, "#ask-query-1 .badge", "doc")
    assert has_element?(view, ~s|#ask-query-1 a[href="/docs/intelligence#ask"]|, title)
    refute has_element?(view, "#ask-query-1-rerun")
  end

  test "live activity follows tool and text events while all diagnostics stay collapsed", %{
    conn: conn
  } do
    owner = self()

    enable!([
      fn _request ->
        send(owner, {:ask_held, self()})

        receive do
          :release ->
            {:tool_call, "run_query",
             %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}}}
        after
          5_000 -> {:error, :fixture_not_released}
        end
      end,
      {:text, ["Grounded answer."]}
    ])

    {:ok, view, _} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{question: "Count projects"}) |> render_submit()
    assert_receive {:ask_held, provider}, 5_000
    assert has_element?(view, "#ask-status[role=status][aria-live=polite]", "Thinking")

    [details_id] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("details[data-ask-details]")
      |> LazyHTML.attribute("id")

    for {index, name, label} <- [
          {101, "run_query", "Querying data"},
          {102, "read_docs", "Reading documentation"},
          {103, "render_chart", "Preparing results"}
        ] do
      emit_event(view, {:tool_call, %{index: index, name: name, args: %{}}})
      assert has_element?(view, "#ask-status", label)

      emit_event(
        view,
        {:tool_result, %{index: index, ok: false, error: "Intermediate tool failure"}}
      )

      assert has_element?(view, "#ask-status", "Preparing answer")

      assert has_element?(
               view,
               "details[data-ask-details] #ask-query-#{index}",
               "Intermediate tool failure"
             )

      refute has_element?(view, "#ask-answer", "Intermediate tool failure")
    end

    emit_event(view, {:text_delta, "A streamed draft"})
    assert has_element?(view, "#ask-status", "Preparing response")
    refute has_element?(view, "#ask-answer", "A streamed draft")
    emit_event(view, {:phase, :single_query})
    assert has_element?(view, "#ask-status", "Preparing a query")
    refute has_element?(view, "#ask-answer", "A streamed draft")
    assert has_element?(view, "details##{details_id}:not([open])")
    send(provider, :release)
    await_question(view)
    assert has_element?(view, "#ask-status", "answered")
    assert has_element?(view, "#ask-answer", "Grounded answer")
    assert has_element?(view, "details[data-ask-details] #ask-result-1")
    view |> form("#ask-form", %{question: "Another question"}) |> render_submit()
    await_question(view)
    refute has_element?(view, "details##{details_id}")
    assert has_element?(view, "details[data-ask-details]:not([open])")
  end

  test "tool-turn narration stays out of Answer while a final response is pending", %{conn: conn} do
    owner = self()

    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}},
       text: "I will count projects before answering."},
      fn _request ->
        send(owner, {:after_query, self()})

        receive do
          :finish_answer -> {:text, ["The scoped project count is ready."]}
        after
          5_000 -> {:error, :fixture_not_released}
        end
      end
    ])

    {:ok, view, _} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{question: "Count projects"}) |> render_submit()
    assert_receive {:after_query, provider}, 5_000
    assert has_element?(view, "#ask-status", "Preparing answer")
    assert has_element?(view, "details[data-ask-details] #ask-query-1")

    assert view
           |> element("#ask-answer")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.text()
           |> String.trim() == ""

    send(provider, :finish_answer)
    await_question(view)
    assert has_element?(view, "#ask-status", "answered")
    assert has_element?(view, "#ask-answer", "The scoped project count is ready.")
    refute has_element?(view, "#ask-answer", "I will count projects before answering.")
  end

  test "an iteration limit does not claim an unfinished model answer exists", %{conn: conn} do
    {:ok, _} = Settings.put("ask.max_iterations", 1, nil, "test")

    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}},
       text: "Planning rather than answering."}
    ])

    {:ok, view, _} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{question: "Count projects"}) |> render_submit()
    await_question(view)
    assert has_element?(view, "#ask-status", "iteration limit")
    assert has_element?(view, "#ask-outcome", "Reached the limit on steps for this question.")
    refute has_element?(view, "#ask-outcome", "partial")
    refute has_element?(view, "#ask-answer", "Planning rather than answering.")
  end

  test "a terminal partial answer is preserved with its failure status", %{conn: conn, user: user} do
    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}},
       text: "Intermediate planning that is not an answer."},
      {:stop, "max_tokens", ["Partial scoped result."]}
    ])

    {:ok, view, _} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{question: "Count projects"}) |> render_submit()
    await_question(view)
    assert has_element?(view, "#ask-status", "max tokens")

    assert has_element?(
             view,
             "#ask-outcome",
             "The model reached its output limit before completing the answer."
           )

    assert has_element?(view, "#ask-answer", "Partial scoped result.")
    refute has_element?(view, "#ask-answer", "Intermediate planning")

    assert [%{outcome: "max_tokens", answer_text: "Partial scoped result."}] =
             AskQuestions.recent(user.id)
  end

  test "a completed question cites the query and keeps supporting evidence in Ask Details",
       %{
         conn: conn,
         user: user
       } do
    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}},
       text: "Counting projects."},
      {:text, ["There is ", "at least one project.", "\nQueries run: 1"]}
    ])

    {:ok, view, _html} = live(conn, ~p"/ask")

    assert has_element?(view, "#ask-form")
    # Cmd+Enter (Ctrl+Enter) in the box sends, and the button says so.
    assert has_element?(view, ~s(#ask-question[phx-hook="SubmitShortcut"]))
    assert has_element?(view, "#ask-shortcut", "to send")
    assert render(element(view, "#ask-ceiling")) =~ "$0.25"
    assert render(element(view, "#ask-consent")) =~ "ask-live-backend, which is remote"

    view
    |> form("#ask-form", %{"question" => "How many projects?"})
    |> render_submit()

    html = await_question(view)

    assert has_element?(view, "#ask-answer")
    refute render(element(view, "#ask-answer")) =~ "Counting projects."
    assert render(element(view, "#ask-answer")) =~ "at least one project."
    assert render(element(view, "#ask-status")) =~ "answered"

    assert has_element?(view, "#ask-query-1")
    assert render(element(view, "#ask-query-1")) =~ "run_query"
    assert render(element(view, "#ask-query-1")) =~ "rows"
    assert has_element?(view, "#ask-query-1-open")
    assert html =~ "/explore?spec="

    assert has_element?(view, "#ask-result-1")
    assert has_element?(view, "#ask-result-1-row-0")
    assert has_element?(view, "details[data-ask-details]:not([open]) > summary", "Ask Details")
    assert has_element?(view, "details[data-ask-details] #ask-query-1")
    assert has_element?(view, "details[data-ask-details] #ask-result-1")
    assert has_element?(view, "details[data-ask-details] #ask-ceiling")
    refute has_element?(view, "details[data-ask-details] #ask-answer")
    refute html =~ "This question"
    refute html =~ "Queries and docs"

    refute has_element?(view, "#ask-cost")
    refute has_element?(view, "#ask-tokens")

    assert [row] = AskQuestions.recent(user.id)

    assert row.question == "How many projects?"
    assert row.outcome == "answered"

    # The question is listed under the box, and can be put back in it.
    assert has_element?(view, "#ask-recent-#{row.id}", "How many projects?")
    view |> element("#ask-recent-#{row.id} button") |> render_click()
    assert has_element?(view, "#ask-question", "How many projects?")
  end

  test "a provider crash displays its category instead of an unexpected error", %{conn: conn} do
    enable!([{:error, {:provider_crashed, {:badarith, [{:erlang, :+, [nil, nil], []}]}}}])
    {:ok, view, _} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{question: "How many projects?"}) |> render_submit()
    html = await_question(view)
    assert html =~ "the model client crashed (badarith)"
    refute html =~ "an unexpected error"
    refute html =~ "erlang"
  end

  test "reading stored content is its own consent, naming who would read it", %{conn: conn} do
    enable!([])

    {:ok, settings, _html} = live(conn, ~p"/configure/intelligence?tab=ask")

    assert has_element?(settings, "#consent-ask-include_content", "separate from enabling Ask")

    assert has_element?(
             settings,
             "#consent-ask-include_content",
             "ask-stub-model on backend ask-live-backend, which is remote"
           )

    {:ok, closed, _html} = live(conn, ~p"/ask")
    assert render(element(closed, "#ask-consent")) =~ "Prompt and response bodies are never sent"

    {:ok, _} = Settings.put("ask.include_content", true, nil, "test")

    {:ok, open, _html} = live(conn, ~p"/ask")
    refute render(element(open, "#ask-consent")) =~ "never sent"
    assert render(element(open, "#ask-consent")) =~ "ask.include_content"
  end

  test "a chart the model drew renders from its result in the answer, and is not a citation", %{
    conn: conn
  } do
    # Two columns from a table every test database has, so the chart has
    # something to bind without seeding committed rows.
    query = %{
      "from" => "projects",
      "aggregate" => [%{"count" => true}, %{"count" => true, "as" => "n"}]
    }

    enable!([
      {:tool_call, "run_query", %{"query" => query}},
      fn request ->
        {:tool_call, "render_chart",
         %{
           "result_id" => last_result_id(request),
           "type" => "table",
           "x" => "count",
           "y" => "n",
           "title" => "Projects, <b>counted</b> twice"
         }}
      end,
      {:text, ["Charted above.\nQueries run: 1"]}
    ])

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "Chart the projects"}) |> render_submit()
    await_question(view)

    assert has_element?(view, "#ask-chart-2")
    chart = render(element(view, "#ask-chart-2"))
    # The model's title is text, never markup.
    assert chart =~ "Projects, &lt;b&gt;counted&lt;/b&gt; twice"
    assert has_element?(view, "#ask-chart-2-plot-row-0")
    assert has_element?(view, ~s(#ask-chart-2-open[href^="/explore?spec="]))
    assert has_element?(view, "details[data-ask-details] #ask-chart-2")
    assert chart =~ "Result 1"

    # The citations list what ran; drawing is not a query.
    assert has_element?(view, "#ask-query-1")
    refute has_element?(view, "#ask-query-2")
  end

  test "the answer renders as bounded markdown, and html the model wrote is escaped", %{
    conn: conn
  } do
    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}}},
      {:text,
       [
         "## Finding\n\n",
         "| Model | Spend |\n|---|---|\n| opus | $4.50 |\n\n",
         "Spend is in `cost_usd`. <script>alert('x')</script>"
       ]}
    ])

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "where did spend go?"}) |> render_submit()
    await_question(view)

    answer = render(element(view, "#ask-answer"))

    assert answer =~ "<h3"
    assert answer =~ "Finding"
    assert answer =~ "<table"
    assert answer =~ "opus"
    assert answer =~ "<code"
    assert answer =~ "cost_usd"
    assert answer =~ "&lt;script&gt;"
    refute answer =~ "<script>"
  end

  test "re-run executes the cited spec again, inline", %{conn: conn} do
    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}}},
      {:text, ["done"]}
    ])

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "count?"}) |> render_submit()
    await_question(view)

    assert has_element?(view, "#ask-query-1-rerun")
    view |> element("#ask-query-1-rerun") |> render_click()

    assert has_element?(view, "#ask-result-1")
    assert render(element(view, "#ask-query-1")) =~ "rows"
  end

  test "a failed tool call is marked failed in the citations and the answer still renders", %{
    conn: conn
  } do
    enable!(
      [
        {:tool_call, "run_query", %{"query" => %{"from" => "nowhere"}}},
        {:text, ["I could not query that."]}
      ],
      mode: "tools"
    )

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "?"}) |> render_submit()
    await_question(view)

    assert render(element(view, "#ask-query-1")) =~ "failed"
    assert render(element(view, "#ask-answer")) =~ "I could not query that."
    refute has_element?(view, "#ask-result-1")
  end

  test "an answer with no query behind it renders behind a warning, and cites nothing", %{
    conn: conn,
    user: user
  } do
    # The model emulates the call in prose and invents the rows; the retry
    # with tool_choice any does not shake a real call loose either.
    enable!(
      [
        {:text,
         [
           ~s({"name": "run_query", "arguments": {"from": "requests"}}\n),
           "| model | total_cost |\n| gpt-4 | 150.00 |"
         ]},
        {:text, ["| model | total_cost |\n| gpt-4 | 150.00 |"]}
      ],
      mode: "tools"
    )

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "which models spent the most?"}) |> render_submit()
    await_question(view)

    assert has_element?(view, "#ask-ungrounded")
    warning = render(element(view, "#ask-ungrounded"))
    assert warning =~ "No queries ran"
    assert warning =~ "cannot be trusted"

    # The text is still shown — behind the warning, not as an answer.
    assert render(element(view, "#ask-answer")) =~ "gpt-4"
    assert render(element(view, "#ask-status")) =~ "ungrounded"
    assert render(element(view, "#ask-citations-none")) =~ "No queries ran"
    refute has_element?(view, "#ask-result-1")

    assert [row] = AskQuestions.recent(user.id)
    assert row.outcome == "ungrounded"
    assert row.stop_reason == "no_tool_use"
  end

  test "a grounded answer keeps today's rendering, with no warning", %{conn: conn} do
    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}}},
      {:text, ["One project.\nQueries run: 1"]}
    ])

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "count?"}) |> render_submit()
    await_question(view)

    assert render(element(view, "#ask-status")) =~ "answered"
    refute has_element?(view, "#ask-ungrounded")
    refute has_element?(view, "#ask-citations-none")
    assert has_element?(view, "#ask-result-1")
  end

  test "the cost ceiling stops the question and the page says so", %{conn: conn} do
    enable!([
      {:tool_call, "describe_schema", %{}},
      {:tool_call, "describe_schema", %{}},
      {:text, ["never"]}
    ])

    {:ok, _} = Settings.put("ask.max_cost_usd_per_question", 0.15, nil, "test")

    {:ok, view, _html} = live(conn, ~p"/ask")
    assert render(element(view, "#ask-ceiling")) =~ "$0.15"

    view |> form("#ask-form", %{"question" => "spend?"}) |> render_submit()
    await_question(view)

    assert render(element(view, "#ask-status")) =~ "budget exceeded"
    assert render(element(view, "#ask-outcome")) =~ "cost ceiling"
    refute render(element(view, "#ask-answer")) =~ "never"
  end

  test "auto falls through: the answer is ixway's, the note says so, and the spec is re-runnable",
       %{conn: conn, user: user} do
    enable!([
      {:text, ["I would query the requests table."]},
      {:text, ["Still writing prose."]},
      {:text, [~s({"from": "projects", "aggregate": [{"count": true}]})]}
    ])

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "how many projects?"}) |> render_submit()
    await_question(view)

    assert render(element(view, "#ask-status")) =~ "answered"
    assert has_element?(view, "#ask-single-query")
    assert render(element(view, "#ask-single-query")) =~ "Answered by a single query"
    assert render(element(view, "#ask-single-query-spec")) =~ "projects"
    assert has_element?(view, "#ask-single-query-rerun")
    assert has_element?(view, "#ask-single-query-open")
    assert has_element?(view, "details[data-ask-details] #ask-single-query-spec")
    assert has_element?(view, "details[data-ask-details] #ask-single-query-rerun")
    assert has_element?(view, "details[data-ask-details] #ask-single-query-open")
    refute has_element?(view, "details[data-ask-details] #ask-single-query")
    refute has_element?(view, "#ask-ungrounded")

    # ixway's sentence, and not one word the model wrote.
    answer = render(element(view, "#ask-answer"))
    assert answer =~ "Answered by one query"
    refute answer =~ "Still writing prose"
    refute answer =~ "I would query"

    assert has_element?(view, "#ask-result-1")
    assert has_element?(view, "#ask-query-1")

    view |> element("#ask-single-query-rerun") |> render_click()
    assert has_element?(view, "#ask-result-1")

    assert [row] = AskQuestions.recent(user.id)
    assert row.outcome == "answered"
    assert row.stop_reason == "single_query"
    assert row.tool_calls["mode"] == "auto"
  end

  test "single_query mode with no runnable query shows the raw reply behind the warning", %{
    conn: conn,
    user: user
  } do
    enable!(
      [
        {:text, ["I cannot query that, sorry."]},
        {:text, [~s({"from": "nowhere"})]}
      ],
      mode: "single_query"
    )

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "spend?"}) |> render_submit()
    await_question(view)

    assert render(element(view, "#ask-status")) =~ "ungrounded"
    assert has_element?(view, "#ask-ungrounded")
    refute has_element?(view, "#ask-single-query")
    assert render(element(view, "#ask-answer")) =~ "I cannot query that"
    assert render(element(view, "#ask-answer")) =~ "nowhere"

    assert [row] = AskQuestions.recent(user.id)
    assert row.outcome == "ungrounded"
    assert row.stop_reason == "no_spec"
  end

  test "the mode is named in the consent copy the page shows", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ask")
    assert render(element(view, "#ask-disabled")) =~ "Mode auto"
  end

  test "wide content scrolls inside its own box rather than pushing the page sideways", %{
    conn: conn
  } do
    enable!([
      {:tool_call, "run_query",
       %{"query" => %{"from" => "projects", "aggregate" => [%{"count" => true}]}}},
      {:text, ["One project.\nQueries run: 1"]}
    ])

    {:ok, view, _html} = live(conn, ~p"/ask")
    view |> form("#ask-form", %{"question" => "count?"}) |> render_submit()
    await_question(view)

    assert render(element(view, "#ask-answer")) =~ "overflow-x-auto"
    assert render(element(view, "#ask-answer")) =~ "break-words"
    assert render(element(view, "#ask-result-1-scroll")) =~ "overflow-x-auto"
    assert render(element(view, "#ask-query-1-spec")) =~ "overflow-x-auto"
  end

  # The result_id the loop just returned, read from the transcript the way
  # a model reads it.
  defp last_result_id(request) do
    request.entries
    |> Enum.filter(&(&1.type == :tool_result))
    |> List.last()
    |> then(&Jason.decode!(&1.payload["output"])["result_id"])
  end
end
