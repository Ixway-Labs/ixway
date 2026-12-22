defmodule IxwayWeb.SpendLiveTest do
  @moduledoc """
  The spend page, which is now a renderer and a subscription.

  The folding, coalescing and reconciling live in `Ixway.Observe.Overview` and
  are tested there. What is left here is what this module still owns: that
  spend totals track what the aggregator publishes, that mounting and switching
  windows cost no query, that `:month` — the window only this page offers — is
  wired up, that a broadcast for a window the viewer has left cannot overwrite
  the one they are on, and that the coverage hints stay silent rather than
  reporting a `nil` count as a fact.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Budget, Keys}
  alias Ixway.Observe
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{Eligibility, Insights, TurnInsight, Worker}
  alias Ixway.Observe.Overview
  alias Ixway.Org
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.Drill

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    # `Overview` is a named singleton whose folded state outlives the SQL
    # sandbox rollback, so it carries figures from whatever ran before.
    # Reconciling pins it to *this* test's database.
    :ok = Overview.reconcile()
    :ok
  end

  defp broadcast(overrides \\ %{}) do
    row =
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          project_id: Project.default_id(),
          requested_at: DateTime.utc_now(),
          requested_model: "spend-model",
          resolved_model: "spend-model",
          backend_id: "spend-backend",
          status: "ok",
          http_status: 200,
          stream: false,
          ttft_ms: 10,
          duration_ms: 20,
          input_tokens: 100,
          output_tokens: 10,
          cache_read_tokens: 40,
          cost_usd: "0.25",
          unpriced: false,
          saving_usd: "0.125",
          baseline_unpriced: false,
          interrupted: false,
          session_id: "spend-session"
        },
        overrides
      )
      |> with_input()

    Phoenix.PubSub.broadcast(Ixway.PubSub, Observe.tail_topic(), {:gateway_request, row})
  end

  # The writer's tail carries Input beside the raw meter: Anthropic-style
  # here, so Input is the raw input plus the cache reads. An override that
  # states `total_input_tokens` keeps it.
  defp with_input(%{input_tokens: nil} = row), do: Map.put_new(row, :total_input_tokens, nil)

  defp with_input(row) do
    row
    |> Map.put_new(:total_input_tokens, row.input_tokens + (row[:cache_read_tokens] || 0))
    |> Map.put_new(:uncached_input_tokens, row.input_tokens)
  end

  describe "rendering what the aggregator publishes" do
    test "spend accumulates without the page asking for it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast(%{resolved_model: "published-spend-model"})

      html = settled(view)
      assert html =~ "published-spend-model"
      assert has_element?(view, "#spend-total", "0.25")
      assert has_element?(view, "#spend-requests", "1")

      # Two rows, one total: proves the page is summing the fold rather than
      # rendering whatever the last broadcast happened to carry.
      broadcast(%{resolved_model: "published-spend-model"})

      _ = settled(view)
      assert has_element?(view, "#spend-total", "0.5")
      assert has_element?(view, "#spend-requests", "2")
    end

    test "an unpriced row is counted, never zeroed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast(%{unpriced: true, cost_usd: nil, saving_usd: nil, baseline_unpriced: true})
      broadcast(%{resolved_model: "priced-model"})

      html = settled(view)
      # The count is the `+N` on the figure, not a tile of its own.
      assert has_element?(view, "#spend-total .ix-money-more", "1")
      assert html =~ "1 unpriced request is not in this amount"
      assert html =~ "1 without a priced baseline"
      # An unpriced row contributes nothing, not a confident $0.
      refute html =~ "$0.00"
      assert has_element?(view, "#spend-total", "0.25")
      refute has_element?(view, "#spend-nothing-priced")
    end

    test "a corrected figure is surfaced rather than quietly replaced", %{conn: conn} do
      # Nothing wrote this row to Postgres, so the reconcile disagrees with the
      # fold. The page has to say the total moved under the reader.
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast()
      assert settled(view) =~ "1 new"

      :ok = Overview.reconcile()
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#spend-drift")
      assert render(view) =~ "drifted from the ledger"
    end
  end

  # A fresh or local-only install priced
  # nothing and declared no baseline, and both tiles drew a dash beside
  # "partial" with nothing saying which Settings panel would light them up.
  describe "a fresh install" do
    test "nothing priced reads as that, and links to the pricing panel", %{conn: conn} do
      # A model no price row matches: settled for real, reconciled, read.
      emit(model: "fresh-unpriced-model")
      Observe.sync()
      :ok = Overview.reconcile()

      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, "#spend-nothing-priced", "Nothing priced yet")
      assert has_element?(view, "#spend-total", "no price matched any of the 1 requests")
      refute has_element?(view, "#spend-total", "not in this amount")

      assert has_element?(
               view,
               ~s(#spend-total a#spend-total-pricing[href="/configure/pricing#pricing-overrides"])
             )

      # The tile itself stays a money tile, not a drill.
      assert has_element?(view, "div#spend-total")
    end

    test "with fewer than half the requests priced the token tile leads", %{conn: conn} do
      emit(model: "fresh-unpriced-model")
      Observe.sync()
      :ok = Overview.reconcile()

      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, "#spend-tokens.ix-stat-hero")
      refute has_element?(view, "#spend-total.ix-stat-hero")
      assert has_element?(view, "#spend-total", "Spend subtotal")
    end

    test "a mostly priced window keeps Spend as the hero and has no token tile", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      broadcast()
      _ = settled(view)

      assert has_element?(view, "#spend-total.ix-stat-hero")
      refute has_element?(view, "#spend-tokens")
      refute has_element?(view, "#spend-total", "subtotal")
    end

    test "a window priced under half leads with tokens and states its coverage", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast()
      for _ <- 1..3, do: broadcast(%{unpriced: true, cost_usd: nil})
      _ = settled(view)

      assert has_element?(view, "#spend-tokens.ix-stat-hero")
      assert has_element?(view, "#spend-total", "25.0% of requests priced")
      # The unpriced count is the `+N` on the figure, once.
      assert has_element?(view, "#spend-total .ix-money-more", "3")
    end

    test "a priced window keeps its figure and draws no pricing link", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      broadcast()
      _ = settled(view)

      refute has_element?(view, "#spend-nothing-priced")
      refute has_element?(view, "#spend-total-pricing")
    end

    test "with no baseline declared the saved tile says so and links to its panel", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/spend")
      broadcast(%{saving_usd: nil, baseline_unpriced: true})
      _ = settled(view)

      assert has_element?(view, "#spend-saved", "No baseline declared")

      assert has_element?(
               view,
               ~s(#spend-saved a#spend-saved-baseline[href="/configure/pricing?tab=baseline#pricing-baseline"])
             )
    end

    test "a declared baseline takes the link away", %{conn: conn} do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.put(original, :baseline, %{
          model: "spend-baseline-model",
          effective_from: ~U[2026-01-01 00:00:00Z]
        })
      )

      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, original)
        Ixway.Gateway.Registry.reload()
      end)

      {:ok, view, _html} = live(conn, ~p"/spend")
      broadcast()
      _ = settled(view)

      refute has_element?(view, "#spend-saved-baseline")
      refute has_element?(view, "#spend-saved", "No baseline declared")
      assert has_element?(view, "#spend-saved", "0.13")

      # The rollups carry no request class, so this figure includes Ixway's
      # own calls; the label says so and points at the customer statement.
      assert has_element?(view, "#spend-saved", "Saved vs baseline, all traffic")
      assert has_element?(view, ~s(#spend-saved a#spend-saved-statement[href="/savings"]))
    end
  end

  describe "the key and user slices" do
    test "spend attributes to the key and user the request carried", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast(%{
        virtual_key_id: Ecto.UUID.generate(),
        key_name: "checkout-service",
        account_uuid: "acct-42"
      })

      html = settled(view)
      assert html =~ "checkout-service"
      assert has_element?(view, "#spend-keys")
      assert has_element?(view, "#spend-people-summary")
      # A bare account UUID is not a name; until someone claims it, the
      # request counts as unattributed.
      refute has_element?(view, "#spend-people-summary", "acct-42")
      assert has_element?(view, "#people-unattributed")
    end

    test "a claimed identity shows its person's name and unit, never the UUID", %{conn: conn} do
      {:ok, unit} = Org.create_unit(%{name: "Platform"})
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Maya Chen"})
      {:ok, _} = Org.create_membership(%{principal_id: person.id, org_unit_id: unit.id})

      {:ok, _} =
        Org.claim_identity(%{
          principal_id: person.id,
          kind: "account_uuid",
          value: "acct-claimed"
        })

      {:ok, view, _html} = live(conn, ~p"/spend")
      key_id = Ecto.UUID.generate()
      broadcast(%{virtual_key_id: key_id, key_name: "shared", account_uuid: "acct-claimed"})
      broadcast(%{virtual_key_id: key_id, key_name: "shared", account_uuid: "acct-claimed"})

      html = settled(view)
      assert has_element?(view, "#people-#{person.id}", "Maya Chen")
      assert has_element?(view, "#people-#{person.id}", "Platform")
      assert has_element?(view, "#people-#{person.id}", "2")
      refute html =~ "acct-claimed"
    end

    test "a request carrying neither is shown as unattributed, not dropped", %{conn: conn} do
      # The property the whole slice rests on: every request lands in every
      # dimension. Dropping the ones with no key would make this table sum to
      # less than the total directly above it.
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast()

      assert settled(view) =~ "unattributed"
    end

    test "every request lands in every dimension, so the slices add up", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      key_id = Ecto.UUID.generate()
      broadcast(%{virtual_key_id: key_id, key_name: "one", account_uuid: "acct-1"})
      broadcast(%{virtual_key_id: key_id, key_name: "one", account_uuid: "acct-2"})
      # No key, no user: the row a slice is most likely to lose.
      broadcast()

      _ = settled(view)

      assert has_element?(view, "#spend-requests", "3")

      # 2 + 1 = 3 down the key column. Nobody has claimed anything, so the
      # person column is one unattributed row holding all three.
      assert has_element?(view, ".masu-row:has(#spend-keys-row-#{key_id})", "2")
      assert has_element?(view, ".masu-row:has(#spend-keys-row-unattributed)", "1")
      assert has_element?(view, "#people-unattributed", "3")
    end
  end

  describe "drill-down" do
    test "the count tiles open the ledger over the window; the money tiles stay put", %{
      conn: conn
    } do
      # Nothing priced: there is nothing to rank by cost, so the total does
      # not drill (its note links to pricing instead).
      {:ok, view, _html} = live(conn, ~p"/spend")
      broadcast(%{unpriced: true, cost_usd: nil})
      _ = settled(view)

      assert has_element?(view, ~s(a#spend-requests[href="/requests?via=spend&window=week"]))

      assert has_element?(
               view,
               ~s(a#spend-unpriced[href="/requests?cost=unpriced&via=spend&window=week"])
             )

      assert has_element?(view, "div#spend-total")
      assert has_element?(view, "div#spend-saved")

      pick_window(view, "month")
      assert has_element?(view, ~s(a#spend-requests[href="/requests?via=spend&window=month"]))
    end

    test "a priced total opens the sessions behind it, most expensive first", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      broadcast()
      _ = settled(view)

      [href] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a#spend-total")
        |> LazyHTML.attribute("href")

      assert %URI{path: "/sessions", query: query} = URI.parse(href)

      assert %{"sort" => "cost_usd", "dir" => "desc", "via" => "spend", "window" => "week"} =
               URI.decode_query(query)

      assert has_element?(view, "div#spend-saved")
    end

    test "a reader who cannot open Sessions gets a plain total", %{conn: conn} do
      finance =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: false,
          content_read: false,
          export_content: false
        })

      {:ok, view, _html} = live(log_in_user(conn, finance), ~p"/spend")
      broadcast()
      _ = settled(view)

      assert has_element?(view, "div#spend-total")
      refute has_element?(view, "a#spend-total")
    end

    test "a key row opens the ledger narrowed to its key, and the keyless row to none", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/spend")

      key_id = Ecto.UUID.generate()
      broadcast(%{virtual_key_id: key_id, key_name: "drilled-key"})
      broadcast()
      _ = settled(view)

      href = "/requests?key=drilled-key&via=spend&window=week"
      assert has_element?(view, ~s(#spend-keys-row-#{key_id} a[data-row-link][href="#{href}"]))

      none =
        Drill.to({:requests, Filter.put(Filter.new(:requests), {:key, :exists, false})}, %{
          window: :week,
          via: :spend
        })

      assert has_element?(view, ~s(#spend-keys-row-unattributed a[href="#{none}"]))

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#spend-keys-row-#{key_id} a") |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-key-drilled-key", "Key: drilled-key")
      assert has_element?(requests, ~s(#scope-via[href="/spend?window=week"]), "Spend")
    end

    test "a budget row opens the key's ledger from its window's start", %{conn: conn} do
      {:ok, key, _token} =
        Keys.create_key(%{name: "budgeted", budget_usd: "10.00", budget_window: "monthly"})

      {:ok, view, _html} = live(conn, ~p"/spend")

      from = Budget.window_start("monthly", DateTime.utc_now())

      href =
        "/requests?from=#{URI.encode_www_form(DateTime.to_iso8601(from))}&key=budgeted&via=spend"

      assert has_element?(
               view,
               ~s(#spend-burndown-row-#{key.id} a[data-row-link][href="#{href}"])
             )
    end

    test "the budget panel is titled Budgets and says each limit is soft", %{conn: conn} do
      {:ok, key, _token} =
        Keys.create_key(%{name: "softkey", budget_usd: "10.00", budget_window: "monthly"})

      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, "h2", "Budgets")
      refute render(view) =~ "Budget burn-down"
      assert has_element?(view, "#burndown-#{key.id}-window")
      assert has_element?(view, "#burndown-meter-#{key.id} [data-soft]")
      assert has_element?(view, "#burndown-meter-#{key.id}", "of")
    end

    test "every breakdown is a noun title over the shared panel", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      broadcast()
      _ = settled(view)

      for {id, title} <- [
            {"spend-people-summary", "Spend by person"},
            {"spend-keys-panel", "Spend by key"},
            {"spend-models-panel", "Spend by model"}
          ] do
        assert has_element?(view, "##{id}", title), title
      end

      for id <- ~w(spend-people-viz spend-keys-viz spend-models-viz) do
        assert has_element?(view, "##{id}-show-chart"), id
        assert has_element?(view, "##{id}-show-table"), id
        assert has_element?(view, "##{id}-measure-tokens"), id
      end
    end

    test "a budgeted key draws a burn-down meter that opens its ledger", %{conn: conn} do
      {:ok, key, _token} =
        Keys.create_key(%{name: "metered", budget_usd: "10.00", budget_window: "monthly"})

      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, "#burndown-meter-#{key.id} [role=meter]")
      assert has_element?(view, "#burndown-meter-#{key.id} a[href*='key=metered']")
      assert has_element?(view, "#spend-burndown-viz-table #spend-burndown")
    end

    test "spend opens on a donut by model with the table one toggle away", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast(%{resolved_model: "donut-model"})
      _ = settled(view)

      assert has_element?(view, "#spend-models-viz-chart #spend-models-donut")
      assert has_element?(view, "#spend-models-viz-table #spend-models")
      assert has_element?(view, "#spend-models-donut", "donut-model")
      assert has_element?(view, "[data-page-ask-context]")
    end

    test "more than six models are sorted bars, not a donut", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      for n <- 1..7, do: broadcast(%{resolved_model: "ranked-model-#{n}"})
      _ = settled(view)

      refute has_element?(view, "#spend-models-donut")
      refute has_element?(view, "#spend-models-donut-tokens")
      assert has_element?(view, "#spend-models-viz-as-cost #spend-models-bar", "ranked-model-7")
      assert has_element?(view, "#spend-models-viz-as-tokens #spend-models-bar-tokens")
      # The table and its drills are unchanged by the encoding.
      assert has_element?(view, "#spend-models-viz-table #spend-models")
    end

    test "the model donut and the key bars also read in tokens: input plus output", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast(%{
        resolved_model: "tok-model",
        key_name: "tok-key",
        virtual_key_id: Ecto.UUID.generate(),
        input_tokens: 1_000,
        total_input_tokens: 1_000,
        output_tokens: 234
      })

      broadcast(%{resolved_model: "blind-model", input_tokens: nil, output_tokens: nil})
      _ = settled(view)

      assert has_element?(view, "#spend-models-viz[data-measure=cost]")
      assert has_element?(view, "#spend-models-viz-as-cost #spend-models-donut")
      assert has_element?(view, "#spend-models-viz-as-tokens #spend-models-donut-tokens")
      assert has_element?(view, "#spend-models-donut-tokens", "tok-model")
      assert has_element?(view, "#spend-models-donut-tokens", "1,234")
      # unknown stays unknown: no arc, no zero
      assert has_element?(view, "#spend-models-donut-tokens", "blind-model")
      refute has_element?(view, ~s(#spend-models-donut-tokens [data-slice="blind-model"]))

      # Few parts: the key breakdown is a donut, like the models'.
      assert has_element?(view, "#spend-keys-viz-as-tokens #spend-keys-donut-tokens", "tok-key")
      assert has_element?(view, "#spend-keys-donut-tokens", "1,234")
    end

    test "a model row links into its composition slice, over the same window", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      broadcast(%{resolved_model: "linked-model", backend_id: "linked-backend"})
      _ = settled(view)

      # The window rides along: composition used to fall back to its own
      # week whatever this page was showing.
      pick_window(view, "month")

      href =
        "/agents/composition?backend=linked-backend&model=linked-model&via=spend&window=month"

      assert has_element?(view, ~s(#spend-models a[href="#{href}"]))

      {:error, {:live_redirect, %{to: ^href}}} =
        view |> element(~s(#spend-models a[href="#{href}"])) |> render_click()

      {:ok, composition, _html} = live(conn, href)
      assert has_element?(composition, "#filter-chip-model-linked-model", "linked-model")
      assert has_element?(composition, "#filter-chip-backend-linked-backend", "linked-backend")
      assert has_element?(composition, ~s(#scope-via[href="/spend?window=month"]), "Spend")
      assert has_element?(composition, "#filter-window-month[checked]")
      refute has_element?(composition, "#filter-window-week[checked]")
    end
  end

  describe "composition of spend" do
    test "prices buckets from recorded line items, and unknown stays unknown", %{conn: conn} do
      Ixway.TreeCorpus.seed_and_derive()
      shift_corpus_into_window()

      request_id =
        Repo.one!(
          from r in "gateway_requests",
            where: not is_nil(r.attribution_budget),
            order_by: [desc: r.attribution_budget],
            limit: 1,
            select: type(r.id, Ecto.UUID)
        )

      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
        set: [
          cost_line_items: [
            %{"usage_type" => "input", "tokens" => 1000, "usd" => "1.00"},
            %{"usage_type" => "output", "tokens" => 500, "usd" => "1.00"}
          ]
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, "#spend-composition-summary")
      refute has_element?(view, "#composition-spend")

      # Most of the corpus carries no price provenance: the note says so,
      # and those tokens appear as unknown money, never $0.00.
      assert has_element?(view, "#spend-composition-unpriced")
      assert has_element?(view, "#spend-composition-summary .badge", "UNPRICED")

      # Every dollar here is labelled estimated, and the one priced request
      # put real dollars somewhere, so the total row exists.
      assert has_element?(view, "#spend-composition-summary .badge", "estimated")
      assert has_element?(view, "#spend-composition-summary-total", "Total estimated")

      # Three rows at most, a remainder, and one drill into the owner over
      # the same window.
      assert has_element?(view, "#spend-composition-summary-remainder")

      assert has_element?(
               view,
               ~s(#spend-composition-summary-drill[href^="/agents/composition"][href*="window=week"])
             )
    end

    test "the disconnected render does not pay for it", %{conn: conn} do
      # This is the page's most expensive read by a wide margin — a grouped
      # scan over every live attribution in the window plus the price
      # provenance behind it — and the disconnected mount's HTML is thrown
      # away one round trip later. Running it twice per page load is pure
      # waste on the landing page of a dashboard.
      Ixway.TreeCorpus.seed_and_derive()
      shift_corpus_into_window()

      refute html_response(get(conn, ~p"/spend"), 200) =~ "spend-composition-summary"

      {:ok, view, _html} = live(conn, ~p"/spend")
      assert has_element?(view, "#spend-composition-summary")
    end
  end

  # The corpus's timestamps are fixed (2026-08-03); the page windows on
  # `requested_at`. One constant shift moves the whole corpus to "just now"
  # without reordering anything it derived.
  defp shift_corpus_into_window do
    base = ~U[2026-08-03 20:00:00.000000Z]
    delta = DateTime.diff(DateTime.utc_now(), base, :second) - 3600

    from(r in "gateway_requests",
      update: [
        set: [requested_at: fragment("? + make_interval(secs => ?)", r.requested_at, ^delta)]
      ]
    )
    |> Repo.update_all([])
  end

  describe "spend by purpose and by what it produced" do
    setup do
      original = Application.get_env(:ixway, Ixway.Observe.Extract)
      Application.put_env(:ixway, Ixway.Observe.Extract, backend: Ixway.ExtractStubBackend)

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Ixway.Observe.Extract, original),
          else: Application.delete_env(:ixway, Ixway.Observe.Extract)
      end)

      Ixway.TreeCorpus.seed_and_derive(store_content: true)

      for turn_id <- Eligibility.eligible_turn_ids() do
        :ok =
          Worker.perform(%Oban.Job{
            args: Extract.automatic_args(%{"turn_id" => turn_id})
          })
      end

      shift_corpus_into_window()
      :ok
    end

    test "all-unpriced purpose and product summaries show unknown cost", %{conn: conn} do
      Repo.update_all("gateway_requests", set: [cost_usd: nil, unpriced: true])
      {:ok, view, _html} = live(conn, ~p"/spend")
      assert has_element?(view, "#spend-purpose-summary", "UNPRICED")
      assert has_element?(view, "#spend-kind-summary", "UNPRICED")
      refute has_element?(view, "#spend-purpose-summary", "$0.00")
      refute has_element?(view, "#spend-kind-summary", "$0.00")
    end

    test "priced zero remains a known subtotal beside unpriced requests", %{conn: conn} do
      Repo.update_all("gateway_requests", set: [cost_usd: nil, unpriced: true])

      id =
        Repo.one(
          from r in "gateway_requests",
            where: not is_nil(r.serving_turn_id),
            select: r.id,
            limit: 1
        )

      Repo.update_all(from(r in "gateway_requests", where: r.id == ^id),
        set: [cost_usd: Decimal.new(0), unpriced: false]
      )

      {:ok, view, _html} = live(conn, ~p"/spend")
      assert has_element?(view, "#spend-purpose-summary", "$0.00")
      assert has_element?(view, "#spend-purpose-summary .ix-money-more")
    end

    test "spend lands under the purpose of the turn it served", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, "#spend-purpose-summary")
      assert has_element?(view, "#spend-purpose-rows", "Fix")
    end

    # Spend is an aggregate page. Its links to Gateway › Requests,
    # Insights, Outputs and People each ask that page, so a finance reader
    # keeps the figures and loses only the links those pages would refuse.
    test "a finance reader gets no link to Requests, Insights, Outputs or People", %{conn: conn} do
      finance =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: false,
          content_read: false,
          export_aggregate: true
        })

      {:ok, view, _html} = live(log_in_user(conn, finance), ~p"/spend")
      broadcast()
      _ = settled(view)

      assert has_element?(view, "#spend-requests")
      assert has_element?(view, "#spend-purpose-summary")

      for path <- ~w(/requests /insights /outputs /workforce) do
        refute has_element?(view, ~s(a[href^="#{path}"])), path
      end

      # Composition is aggregate too, and opens for them.
      assert has_element?(view, ~s(a[href^="/agents/composition"]))
    end

    test "an org-wide reader keeps the Requests, Insights and Outputs links", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      broadcast()
      _ = settled(view)

      for path <- ~w(/requests /insights /outputs) do
        assert has_element?(view, ~s(a[href^="#{path}"])), path
      end
    end

    # `/turns` admits an org-wide reader only.
    test "a reader Turns refuses sees purposes and kinds without a Turns link", %{conn: conn} do
      finance =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: false,
          content_read: false,
          export_aggregate: true
        })

      {:ok, view, _html} = live(log_in_user(conn, finance), ~p"/spend")

      assert has_element?(view, "#spend-purpose-rows", "Fix")
      refute has_element?(view, ~s(a[href^="/turns"]))
    end

    # ADR-0064: a purpose is a set of turns and `/turns` lists it under the
    # same window; the residual rows name a reason, not a slice.
    test "a purpose row opens its turns, and a residual stays put", %{conn: conn} do
      [first | _rest] = Insights.turns(Filter.new(:turns))

      Repo.update_all(
        from(ti in TurnInsight, where: ti.id == type(^first.turn_insight_id, Ecto.UUID)),
        set: [activity: "implement"]
      )

      {:ok, view, _html} = live(conn, ~p"/spend")

      href = "/turns?activity=fix&domain=software&via=spend&window=week"
      link = ~s(#spend-purpose-rows a[data-row-link][href="#{href}"])
      assert has_element?(view, link)

      # A residual names a reason, not a slice of turns: it has no link.
      refute has_element?(view, ~s(#spend-purpose-rows a[href^="/turns"][href*="overhead"]))

      {:error, {:live_redirect, %{to: to}}} = view |> element(link) |> render_click()

      {:ok, turns, _html} = live(conn, to)
      assert has_element?(turns, "#filter-chip-activity-fix")
      assert has_element?(turns, "#turns-table .masu-body .masu-row")
      refute has_element?(turns, ".masu-row:has(#turns-table-row-#{first.turn_id})")
    end

    test "a kind row opens the turns that produced it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      href = "/turns?kind=answer&via=spend&window=week"
      assert has_element?(view, ~s(#spend-kind-answer-turns[href="#{href}"]))

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#spend-kind-answer-turns") |> render_click()

      {:ok, turns, _html} = live(conn, to)
      assert has_element?(turns, "#filter-chip-kind-answer", "Product kind: Answer")

      rows = Insights.turns(Filter.new(:turns))
      with_product = Enum.find(rows, &(&1.products > 0))
      without = Enum.find(rows, &(&1.products == 0))
      assert has_element?(turns, ".masu-row:has(#turns-table-row-#{with_product.turn_id})")
      refute has_element?(turns, ".masu-row:has(#turns-table-row-#{without.turn_id})")
    end

    test "the produced breakdown says its slices overlap rather than summing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, "#spend-kind-summary")
      assert has_element?(view, "#spend-kind-answer")

      # A turn can produce several kinds and is counted under each, so the
      # remainder carries no sum the way the purpose summary's does.
      refute has_element?(view, "#spend-kind-summary-remainder .tabular-nums")
    end
  end

  describe "summaries of reports other pages own" do
    test "the duplicated full reports are gone and the summaries drill to their owners", %{
      conn: conn
    } do
      Ixway.TreeCorpus.seed_and_derive()
      shift_corpus_into_window()
      {:ok, view, _html} = live(conn, ~p"/spend?window=month")

      for table <- ~w(spend-purpose spend-kind composition-spend) do
        refute has_element?(view, "table##{table}"), "#{table} is still a full report"
      end

      for {id, path} <- [
            {"spend-purpose-summary", "/insights"},
            {"spend-kind-summary", "/outputs"},
            {"spend-composition-summary", "/agents/composition"}
          ] do
        assert has_element?(view, "##{id}"), "#{id} missing"
        assert has_element?(view, ~s(##{id}-drill[href^="#{path}"][href*="window=month"]))
        refute has_element?(view, "##{id} li:nth-child(7)"), "#{id} lists more than a summary"
      end

      # The person panel is a pageable table, not a summary, and still opens
      # People over the same window.
      assert has_element?(
               view,
               ~s(#spend-people-summary-drill[href^="/workforce"][href*="window=month"])
             )
    end

    test "the person panel lists every person, biggest spend first, unattributed last", %{
      conn: conn
    } do
      # Seven people with spend in the reverse of their creation order, so
      # neither insertion order nor "the first three" can pass for ranking.
      for n <- 1..7 do
        {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Person #{n}"})

        {:ok, _} =
          Org.claim_identity(%{
            principal_id: person.id,
            kind: "account_uuid",
            value: "acct-s#{n}"
          })
      end

      {:ok, view, _html} = live(conn, ~p"/spend")

      for n <- 1..7 do
        broadcast(%{
          virtual_key_id: Ecto.UUID.generate(),
          key_name: "k#{n}",
          account_uuid: "acct-s#{n}",
          cost_usd: to_string(n)
        })
      end

      # One request nobody claimed, and the most expensive of all.
      broadcast(%{cost_usd: "50"})

      html = settled(view)
      ids = html |> query_all("table#spend-people tbody tr") |> LazyHTML.attribute("id")

      assert length(ids) == 8
      assert List.last(ids) == "people-unattributed"

      names = column_text(html, "table#spend-people tbody tr td:first-child")

      assert Enum.take(names, 7) == for(n <- 7..1//-1, do: "Person #{n}")

      # The bar chart ranks the same people, so it can never disagree.
      assert has_element?(view, "#spend-people-bar")
      refute has_element?(view, "#spend-people-summary-remainder")
    end

    test "the person table sorts by a clicked column and keeps unattributed last", %{conn: conn} do
      for n <- 1..3 do
        {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Sort #{n}"})

        {:ok, _} =
          Org.claim_identity(%{
            principal_id: person.id,
            kind: "account_uuid",
            value: "acct-sort#{n}"
          })
      end

      {:ok, view, _html} = live(conn, ~p"/spend")

      for n <- 1..3 do
        broadcast(%{account_uuid: "acct-sort#{n}", cost_usd: to_string(n)})
      end

      broadcast()
      _ = settled(view)

      html = view |> element("#sort-people-label") |> render_click()
      names = column_text(html, "table#spend-people tbody tr td:first-child")

      assert names == ["Sort 1", "Sort 2", "Sort 3", "Unattributed"]
    end
  end

  describe "budget burn-down people" do
    test "a budget row is led by its person and the ownerless key says so", %{conn: conn} do
      {:ok, owned, _} =
        Keys.create_key(%{name: "owned-key", budget_usd: "10.00", budget_window: "monthly"})

      {:ok, orphan, _} =
        Keys.create_key(%{name: "orphan-key", budget_usd: "10.00", budget_window: "monthly"})

      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Grace Hopper"})

      Repo.delete_all(
        from i in Org.PrincipalIdentity,
          where: i.kind == "virtual_key" and i.value in ^[owned.id, orphan.id]
      )

      {:ok, _} =
        Org.claim_identity(%{principal_id: person.id, kind: "virtual_key", value: owned.id})

      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, "#burndown-row-#{owned.id}", "Grace Hopper")
      assert has_element?(view, "#burndown-row-#{owned.id}", "owned-key")

      assert has_element?(
               view,
               ~s(#burndown-#{owned.id}-person[href*="#{person.id}"][href*="via=spend"])
             )

      assert has_element?(view, "#burndown-row-#{orphan.id}", "orphan-key")
      assert has_element?(view, "#burndown-#{orphan.id}-no-owner", "No owner")
      refute has_element?(view, "#burndown-#{owned.id}-no-owner")
    end

    test "rows come fullest budget first, and an empty list offers to set one", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      assert has_element?(view, "#spend-burndown-set", "Set a budget")

      {:ok, _low, _} =
        Keys.create_key(%{name: "bd-low", budget_usd: "10.00", budget_window: "monthly"})

      {:ok, high, _} =
        Keys.create_key(%{name: "bd-high", budget_usd: "10.00", budget_window: "monthly"})

      Observe.Rollups.seed_budget_spend(
        high.id,
        Budget.window_key_string(Budget.window_key("monthly", DateTime.utc_now())),
        9_000_000
      )

      {:ok, view, _html} = live(conn, ~p"/spend")
      refute has_element?(view, "#spend-burndown-set")

      names = column_text(render(view), "#spend-burndown-meters li")

      assert length(names) == 2
      assert hd(names) =~ "bd-high"
    end
  end

  describe "windows" do
    test "mounting costs no query", %{conn: conn} do
      # The figures come from a call into memory, so opening the page is as
      # fast against a month of ledger as an empty one.
      queries = count_queries(fn -> {:ok, _view, _html} = live(conn, ~p"/spend") end)

      assert ledger_queries(queries) == [],
             "mount aggregated the ledger instead of reading the aggregator:\n" <>
               Enum.map_join(ledger_queries(queries), "\n", &("  " <> &1))
    end

    test "switching windows costs no query either", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      queries =
        count_queries(fn ->
          pick_window(view, "day")
          pick_window(view, "month")
        end)

      assert ledger_queries(queries) == [],
             "switching windows aggregated the ledger #{length(ledger_queries(queries))} time(s)"
    end

    test "the 30-day window is subscribed, not just selected", %{conn: conn} do
      # `:month` exists in the aggregator for this page alone, so nothing else
      # would catch it being maintained but never listened to.
      {:ok, view, _html} = live(conn, ~p"/spend")
      pick_window(view, "month")

      broadcast(%{resolved_model: "month-window-model"})

      assert settled(view) =~ "month-window-model"
      assert has_element?(view, "#spend-requests", "1")
    end

    test "a broadcast for a window the viewer left is ignored", %{conn: conn} do
      # Every node publishes all four windows. A stale one arriving after a
      # switch must not overwrite the window actually on screen.
      {:ok, view, _html} = live(conn, ~p"/spend")
      pick_window(view, "day")

      send(view.pid, {:overview, :week, snapshot(model: "wrong-window-model", requests: 99)})

      refute render(view) =~ "wrong-window-model"
      refute has_element?(view, "#spend-requests", "99")
    end

    test "a broadcast for the current window is applied", %{conn: conn} do
      # The control for the test above: same message shape, right window.
      {:ok, view, _html} = live(conn, ~p"/spend")

      send(view.pid, {:overview, :week, snapshot(model: "wrong-window-model", requests: 99)})

      assert render(view) =~ "wrong-window-model"
      assert has_element?(view, "#spend-requests", "99")
    end
  end

  describe "coverage hints before the first reconcile" do
    test "an unloaded window states nothing rather than stating nil", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      send(view.pid, {:overview, :week, empty_snapshot()})

      # A missing clause does not read as "nil" — `"#{nil}"` is the empty
      # string — so the tell is the sentence appearing at all, describing a
      # coverage shortfall nobody has measured yet.
      html = render(view)
      refute html =~ "not in this amount"
      refute html =~ "without a priced baseline"

      # Nor may an unmeasured window claim clean coverage. These are the
      # zero-count wordings from `IxwayWeb.OverviewShared`, which unified the
      # hints this page and the overview had let drift apart.
      refute html =~ "all requests priced"
      refute html =~ "Counterfactual against the declared baseline"

      # `nil > 0` is true under Elixir's term ordering, so an unguarded count
      # would offer the unpriced requests for a count it does not have.
      refute has_element?(view, "#spend-unpriced")
    end
  end

  describe "the period delta and spend over time" do
    test "Spend states its change against the week before, and the bins chart it", %{
      conn: conn
    } do
      now = DateTime.utc_now()
      record!("prev", "1.00", DateTime.add(now, -8, :day))
      record!("cur-a", "1.00", DateTime.add(now, -3, :day))
      record!("cur-b", "2.00", DateTime.add(now, -3, :day))
      reconcile!()

      {:ok, view, _html} = live(conn, ~p"/spend")
      render_async(view)

      # $3.00 this week against $1.00 the week before.
      assert has_element?(view, "#spend-total", "+200.0% vs previous")

      # A week bins by the day; the day of the two current requests holds both.
      assert has_element?(view, "#spend-trend", "Daily")
      assert has_element?(view, "#spend-trend-viz #spend-trend-chart")
      assert has_element?(view, "#spend-trend-rows", "$3.00")
      refute has_element?(view, "#spend-trend-rows", "$1.00")
    end

    test "a partly unpriced period on either side draws no delta", %{conn: conn} do
      now = DateTime.utc_now()
      record!("prev", "1.00", DateTime.add(now, -8, :day))
      record!("prev-unpriced", nil, DateTime.add(now, -8, :day))
      record!("cur", "3.00", DateTime.add(now, -3, :day))
      reconcile!()

      {:ok, view, _html} = live(conn, ~p"/spend")
      render_async(view)

      assert has_element?(view, "#spend-total", "$3.00")
      refute has_element?(view, "#spend-total", "vs previous")
    end

    test "a bin with nothing priced is unknown in the table, not zero", %{conn: conn} do
      now = DateTime.utc_now()
      record!("priced", "2.00", DateTime.add(now, -3, :day))
      record!("unpriced", nil, DateTime.add(now, -5, :day))
      reconcile!()

      {:ok, view, _html} = live(conn, ~p"/spend")
      render_async(view)

      assert has_element?(view, "#spend-trend-rows", "$2.00")
      assert has_element?(view, "#spend-trend-rows", "UNPRICED")
    end

    test "with nothing in the window the panel says so rather than drawing zeros", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      render_async(view)

      assert has_element?(view, "#spend-trend-empty")
      refute has_element?(view, "#spend-trend-chart")
      refute has_element?(view, "#spend-total", "vs previous")
    end

    test "a calendar month compares with the calendar month before it", %{conn: conn} do
      this_month = Date.beginning_of_month(Date.utc_today())
      month = this_month |> Date.add(-1) |> Date.beginning_of_month()
      before = month |> Date.add(-1) |> Date.beginning_of_month()

      # The first half hour of the month before: inside that calendar month,
      # and outside the equally long window before whenever the month before
      # is the longer one (as October is to November).
      record!("before", "2.00", DateTime.new!(before, ~T[00:30:00.000000]))
      record!("month", "4.00", DateTime.new!(Date.add(month, 9), ~T[12:00:00.000000]))

      {:ok, view, _html} =
        live(
          conn,
          "/spend?from=#{Date.to_iso8601(month)}T00:00:00Z&to=#{Date.to_iso8601(this_month)}T00:00:00Z"
        )

      render_async(view)

      # $4.00 against the whole previous calendar month's $2.00.
      assert has_element?(view, "#spend-total", "+100.0% vs previous")
    end

    test "a key clause narrows the delta and the bins to that key", %{conn: conn} do
      {:ok, key_a, _token} = Keys.create_key(%{name: "delta-key-a"})
      {:ok, key_b, _token} = Keys.create_key(%{name: "delta-key-b"})
      now = DateTime.utc_now()
      record!("a-prev", "1.00", DateTime.add(now, -8, :day), key_a.id)
      record!("a-cur", "1.50", DateTime.add(now, -3, :day), key_a.id)
      record!("b-prev", "9.00", DateTime.add(now, -8, :day), key_b.id)
      record!("b-cur", "7.00", DateTime.add(now, -3, :day), key_b.id)
      reconcile!()

      {:ok, view, _html} = live(conn, ~p"/spend?key=delta-key-a")
      render_async(view)

      # Key A alone: $1.50 against $1.00. Key B's dollars are in neither.
      assert has_element?(view, "#spend-total", "+50.0% vs previous")
      assert has_element?(view, "#spend-trend-rows", "$1.50")
      refute has_element?(view, "#spend-trend-rows", "$7.00")
      refute has_element?(view, "#spend-trend-rows", "$8.50")
    end
  end

  # A settled request written straight to the ledger at `at`, priced at
  # `cost` (nil: unpriced), then folded into the rollups the fold reconciles
  # from.
  defp record!(tag, cost, at, key_id \\ nil) do
    Repo.insert!(%Ixway.Observe.RequestRecord{
      virtual_key_id: key_id,
      status: "ok",
      http_status: 200,
      requested_model: "delta-model",
      resolved_model: "delta-model",
      backend_id: "delta-backend",
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      request_class: "main",
      requested_at: at,
      completed_at: at,
      cost_usd: cost && Decimal.new(cost),
      unpriced: is_nil(cost),
      usage: %{"input_tokens" => 100, "output_tokens" => 10},
      total_input_tokens: 100,
      idempotency_key: :crypto.hash(:sha256, "delta-#{tag}"),
      chain_id: "delta-chain-#{tag}",
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "delta-row-#{tag}"),
      hash_version: 1,
      inserted_at: at
    })
  end

  defp reconcile! do
    :ok = Observe.Rollups.rebuild()
    :ok = Observe.Spend.rebuild()
    :ok = Overview.reconcile()
  end

  # ADR-0064: any clause set takes the page off the fold and onto the
  # throttled query lane; the headline, the slices and the queried sections
  # narrow together, and the heading says which lane it is on.
  describe "the query lane" do
    test "a key clause narrows every table and the pulse becomes a stamp", %{conn: conn} do
      {:ok, key_a, _token} = Keys.create_key(%{name: "lane-key-a"})
      {:ok, key_b, _token} = Keys.create_key(%{name: "lane-key-b"})
      emit(key: key_a, model: "lane-model-a", account_uuid: "lane-acct-a")
      emit(key: key_b, model: "lane-model-b", account_uuid: "lane-acct-b")
      Observe.sync()
      :ok = Overview.reconcile()

      {:ok, view, _html} = live(conn, ~p"/spend?key=lane-key-a")

      assert has_element?(view, "#spend-filtered", "filtered")
      refute has_element?(view, "#spend-live")
      assert has_element?(view, "#filter-chip-key-lane-key-a", "Key: lane-key-a")

      assert has_element?(view, "#spend-requests", "1")
      assert has_element?(view, "#spend-keys-row-#{key_a.id}")
      refute has_element?(view, "#spend-keys-row-#{key_b.id}")
      assert has_element?(view, "#spend-models .masu-body .masu-row", "lane-model-a")
      refute has_element?(view, "#spend-models .masu-body .masu-row", "lane-model-b")

      # The key's own row and the tiles carry the page's scope; the row's
      # key replaces the page's, not stacks on it.
      assert has_element?(
               view,
               ~s(#spend-keys-row-#{key_a.id} a[href="/requests?key=lane-key-a&via=spend&window=week"])
             )

      assert has_element?(
               view,
               ~s(a#spend-requests[href="/requests?key=lane-key-a&via=spend&window=week"])
             )

      # Off the chip, back on the fold — with both keys.
      view |> element("#filter-chip-key-lane-key-a-remove") |> render_click()
      assert_patch(view, "/spend")
      assert has_element?(view, "#spend-live")
      assert has_element?(view, "#spend-keys-row-#{key_b.id}")
    end

    test "a class clause reads the raw ledger, and the stamp says so", %{conn: conn} do
      emit(model: "lane-model-a")
      Observe.sync()

      Repo.update_all(from(r in "gateway_requests", where: r.resolved_model == "lane-model-a"),
        set: [request_class: "ixway_extraction"]
      )

      :ok = Overview.reconcile()

      {:ok, view, _html} = live(conn, ~p"/spend?not[class]=ixway_extraction")
      assert has_element?(view, ~s(#spend-filtered[title^="Read from the raw ledger"]))
      refute has_element?(view, "#spend-models .masu-body .masu-row", "lane-model-a")
      assert has_element?(view, "#spend-requests", "0")
    end

    test "a dimension this page cannot apply is an ignored chip, never a silent slice", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/spend?archetype=focused_task")

      assert has_element?(view, "#filter-ignored-archetype", "ignored archetype=focused_task")
      assert has_element?(view, "#spend-live")
    end
  end

  # The picker is part of the filter form: a preset click posts the form,
  # which patches the URL, which re-enters the lane.
  defp pick_window(view, preset) do
    view
    |> element("#spend-filters")
    |> render_change(%{"window" => preset, "_target" => ["window"]})
  end

  defp emit(opts) do
    model = Keyword.fetch!(opts, :model)
    at = DateTime.utc_now()

    Observe.emit(%Ixway.Observe.Envelope{
      key: opts[:key],
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{
        id: "lane-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header",
        account_uuid: opts[:account_uuid]
      },
      request_body: ~s({"model":"#{model}","messages":[]}),
      response_body: ~s({"usage":{"input_tokens":100,"output_tokens":10}}),
      requested_model: model,
      resolved_model: model,
      backend_id: "lane-backend",
      egress_path: :passthrough
    })
  end

  defp snapshot(opts) do
    model = Keyword.fetch!(opts, :model)
    requests = Keyword.fetch!(opts, :requests)
    empty = empty_snapshot()

    summary =
      %{
        empty.summary
        | requests: requests,
          errors: 0,
          unpriced: 0,
          baseline_unpriced: 0,
          interrupted: 0,
          input_tokens: 0,
          output_tokens: 0,
          cache_read_tokens: 0
      }

    models = [
      %{
        model: model,
        backend_id: "b",
        requests: requests,
        unpriced: 0,
        cost_usd: nil,
        input_tokens: 0,
        output_tokens: 0
      }
    ]

    %{empty | summary: summary, models: models}
  end

  # Everything nil, exactly as the aggregator reports a window it has not yet
  # loaded.
  defp empty_snapshot do
    %{
      summary: %{
        requests: nil,
        errors: nil,
        unpriced: nil,
        baseline_unpriced: nil,
        interrupted: nil,
        cost_usd: nil,
        saving_usd: nil,
        input_tokens: nil,
        output_tokens: nil,
        cache_read_tokens: nil,
        from: nil
      },
      hourly: [],
      models: [],
      keys: [],
      identities: [],
      live_rows: 0,
      watermark: nil,
      from: nil,
      drift: nil
    }
  end

  # The aggregator coalesces, so a fold is not published synchronously with the
  # broadcast that caused it. Forcing the publish and then flushing the view's
  # mailbox is deterministic; waiting out the interval would assert on the
  # clock.
  defp settled(view) do
    _published = Overview.flush()
    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp count_queries(fun) do
    parent = self()
    handler = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _e, _m, meta, _c -> send(parent, {:query, meta[:query], meta[:options] || []}) end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    drain([])
  end

  defp drain(acc) do
    receive do
      {:query, q, options} -> drain([{q, options} | acc])
    after
      50 -> acc
    end
  end

  # Queries the *spend page* is responsible for. Authentication legitimately
  # loads the current user on mount, and counting that would make this assert
  # something the page does not control.
  #
  # The composition-spend section is the page's second sanctioned ledger read
  # (the burn-down being the first): attribution rows are derivation output
  # and cannot ride the ingest tail, so that section is queried on the same
  # fold-driven throttle. Its reads identify themselves via telemetry
  # options rather than by query text, so an *unmarked* ledger aggregate —
  # the regression this guard exists for — still fails.
  # Two sections read the ledger on purpose and tag themselves so this guard
  # can tell them from an accidental aggregation: the composition spend view,
  # whose attribution rows cannot be folded, and the purpose breakdown, whose
  # labels must not be folded — ADR-0034 keeps LLM-derived values out of
  # `spend_rollups` so their staleness stays detectable via `taxonomy_version`.
  # The Spend tile's previous period and the spend-over-time bins
  # (`SpendShare.totals/2`, filter-aware ledger bins) are read off the
  # mount in one task on their own throttle, and tag themselves too.
  defp ledger_queries(queries) do
    for {query, options} <- queries,
        String.contains?(query, "gateway_requests"),
        options[:composition_spend] != true,
        options[:purpose_spend] != true,
        options[:work_context_spend] != true,
        options[:spend_history] != true,
        do: query
  end

  defp query_all(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp column_text(html, selector) do
    html |> query_all(selector) |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end
end
