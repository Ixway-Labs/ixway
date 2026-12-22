defmodule IxwayWeb.WasteLiveTest do
  @moduledoc """
  The cache-misses section of the waste page: the miss partition
  rendered so a reader can check it.

  The rest of the page is covered by `IxwayWeb.CostPagesTest`. What this file
  owns is that all six classes are on the page whether or not the window has
  a request in them — an empty class is a fact about the traffic, not a row to
  hide — and that a settled, derived conversation lands in the rows the
  classifier says it should.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.{Observe, Repo}
  alias Ixway.Observe.{CacheTruth, Derive, Envelope, RequestRecord}
  alias Ixway.Query.Filter
  alias IxwayWeb.Drill

  @model "waste-live-model"

  setup :register_and_log_in_user

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp settle!(attrs) do
    base = %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: @model,
      resolved_model: @model,
      backend_id: "waste-live-backend",
      session: %{
        id: "waste-live-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end

  @first ~s({"model":"#{@model}","messages":[{"role":"user","content":[{"type":"text","text":"alpha beta gamma","cache_control":{"type":"ephemeral","ttl":"1h"}}]}]})

  @second ~s({"model":"#{@model}","messages":[{"role":"user","content":[{"type":"text","text":"alpha beta gamma"}]},) <>
            ~s({"role":"assistant","content":"reply"},{"role":"user","content":[{"type":"text","text":"delta","cache_control":{"type":"ephemeral","ttl":"1h"}}]}]})

  # A conversation whose second turn reads exactly what the first wrote: one
  # cold start, one hit.
  defp settle_conversation! do
    settle!(
      request_body: @first,
      usage_override: %{
        "input_tokens" => 100,
        "output_tokens" => 10,
        "cache_write_1h_tokens" => 900
      }
    )

    Observe.sync()
    run_derivation!()

    settle!(
      request_body: @second,
      usage_override: %{
        "input_tokens" => 200,
        "output_tokens" => 50,
        "cache_read_tokens" => 900,
        "cache_write_1h_tokens" => 100
      }
    )

    Observe.sync()
    run_derivation!()
  end

  defp run_derivation! do
    Oban.Testing.with_testing_mode(:inline, fn ->
      Repo.all(
        from r in RequestRecord, where: is_nil(r.derived_at), select: type(r.id, Ecto.UUID)
      )
      |> Enum.each(&Derive.enqueue/1)
    end)
  end

  defp row_text(view, class) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(".masu-row:has(#waste-cache-misses-table-row-#{class})")
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
  end

  describe "the lead chart" do
    test "the token identity is one stacked bar, each part a share of Input", %{
      conn: conn
    } do
      settle_conversation!()

      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      assert has_element?(view, "#waste-partition-viz-chart #waste-partition-chart")
      assert has_element?(view, "#waste-partition-chart", "of Input")
      assert has_element?(view, "#waste-partition-viz-table #waste-partition")
      assert has_element?(view, "[data-page-ask-context]")
    end

    test "a window with nothing read shows skeletons, not a zeroed figure", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/waste")

      assert html =~ "waste-skeleton"
      refute html =~ "waste-partition-chart"
    end
  end

  describe "the filter is the URL" do
    test "a backend narrows the partition and the miss table together, and the chip says so", %{
      conn: conn
    } do
      settle_conversation!()

      {:ok, view, _html} = live(conn, ~p"/waste?backend=waste-live-backend")
      render_async(view, 5_000)
      assert has_element?(view, "#filter-chip-backend-waste-live-backend", "waste-live-backend")
      assert has_element?(view, "#waste-cache-misses-partition", "2 classified")

      {:ok, view, _html} = live(conn, ~p"/waste?backend=some-other-backend")
      render_async(view, 5_000)
      assert has_element?(view, "#waste-cache-misses-partition", "0 classified")
      refute has_element?(view, "#waste-unpriced-banner")

      view |> element("#filter-chip-backend-some-other-backend-remove") |> render_click()
      assert_patch(view, "/waste")
      render_async(view, 5_000)
      assert has_element?(view, "#waste-cache-misses-partition", "2 classified")
    end

    test "a cache-miss class arriving by link narrows the miss table to its own row", %{
      conn: conn
    } do
      settle_conversation!()

      {:ok, view, _html} = live(conn, ~p"/waste?cache_miss=hit")
      render_async(view, 5_000)

      assert has_element?(view, "#filter-chip-cache_miss-hit", "Cache miss: Hit")
      assert row_text(view, "hit") =~ "1"
      assert has_element?(view, "#waste-cache-misses-partition", "1 classified")
    end

    test "a dimension the page cannot apply is an ignored chip, and a drill finds its way back",
         %{conn: conn} do
      settle_conversation!()

      href =
        Drill.to({:waste, Filter.new(:requests)}, %{
          window: :month,
          via: :spend
        })

      {:ok, view, _html} = live(conn, href <> "&archetype=debug_loop")
      render_async(view, 5_000)

      assert has_element?(view, "#filter-ignored-archetype", "ignored archetype=debug_loop")
      assert has_element?(view, "#filter-window-month[checked]")
      assert has_element?(view, ~s(#scope-via[href="/spend?window=month"]), "Spend")
      assert has_element?(view, "#waste-cache-misses-partition", "2 classified")
    end
  end

  describe "the discarded-tokens section" do
    test "a cancelled stream reports its prompt in tokens where money is blind", %{conn: conn} do
      settle!(
        request_body: @first,
        status: :client_cancelled,
        interrupted: true,
        usage_override: %{
          "input_tokens" => 1000,
          "output_tokens" => nil,
          "usage_complete" => false
        }
      )

      Observe.sync()
      run_derivation!()

      # Stand in for the hourly counting pass, which test-mode Oban does not
      # run: without it every block is uncounted and the floor is zero.
      Repo.update_all(from(c in "content_blocks"), set: [token_len: 25])

      {:ok, view, _html} = live(conn, ~p"/waste?backend=waste-live-backend")
      render_async(view, 5_000)

      assert has_element?(view, "#waste-discarded-table")

      discarded =
        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("#waste-discarded-table")
        |> LazyHTML.text()
        |> String.replace(~r/\s+/, " ")

      assert discarded =~ "Input, counted locally"
      assert discarded =~ "Output, never counted"

      # The dollar tile is blind here and says so rather than reading $0.00.
      assert has_element?(view, "#waste-interrupted", "never reported an output count")
    end

    test "a window with no interruptions discards nothing", %{conn: conn} do
      settle_conversation!()

      {:ok, view, _html} = live(conn, ~p"/waste?backend=waste-live-backend")
      render_async(view, 5_000)

      assert has_element?(view, "#waste-discarded-table")
      refute has_element?(view, "#waste-discarded-table td", "Output, never counted")
      refute has_element?(view, "#waste-interrupted", "never reported an output count")
    end
  end

  describe "the repetition summary" do
    test "is one line and a drill to Recurring work's Repeats, not the full report", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      refute has_element?(view, "#waste-repetition-table")
      assert has_element?(view, "#waste-repetition-summary", "0 repeated calls")

      assert has_element?(
               view,
               ~s(#waste-repetition-drill[href^="/inference-debt?method=repeats&"][href*="via=waste"]),
               "Repeats"
             )
    end
  end

  describe "the parts the pricing policy supplied (ADR-0300)" do
    test "label an estimate and requests at $0.00 by policy beside the total", %{conn: conn} do
      settle_conversation!()
      [first, second] = Repo.all(from r in RequestRecord, order_by: r.requested_at)

      Repo.update_all(from(r in RequestRecord, where: r.id == ^second.id),
        set: [
          unpriced: false,
          cost_usd: Decimal.new("1"),
          cost_basis: "estimated_api_equivalent",
          replay_overpay_usd: Decimal.new("0.50"),
          waste_unpriced: false
        ]
      )

      Repo.update_all(from(r in RequestRecord, where: r.id == ^first.id),
        set: [unpriced: false, cost_usd: Decimal.new(0), cost_basis: "policy_zero"]
      )

      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      assert has_element?(
               view,
               "#waste-total-parts",
               "incl. $0.50 estimated, not billed · 1 at $0.00 by pricing policy"
             )

      # Said once: on the tile, not again under the breakdown.
      refute has_element?(view, "#waste-subtotal-parts")
    end

    test "say nothing when every price was declared", %{conn: conn} do
      settle_conversation!()

      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      refute has_element?(view, "#waste-total-parts")
    end
  end

  describe "the cache-misses section" do
    test "renders every class on an empty database", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      assert has_element?(view, "#waste-cache-misses")
      assert has_element?(view, "#waste-cache-misses-table")

      # The partition is visible even when it is empty: a class with no
      # requests is a row reading 0, not a row that is missing.
      for class <- CacheTruth.classes() do
        assert has_element?(
                 view,
                 ".masu-body .masu-row:has(#waste-cache-misses-table-row-#{class})"
               ),
               "expected a row for #{class}"
      end

      assert has_element?(view, "#waste-cache-misses-partition", "0 classified")
    end

    # ADR-0064: a class is a plain column; its row opens the ledger narrowed
    # to it under this page's chips, and the tiles open the requests they
    # priced.
    test "a class row and the two request tiles open the ledger", %{conn: conn} do
      settle_conversation!()

      {:ok, view, _html} = live(conn, ~p"/waste?backend[]=waste-live-backend")
      render_async(view, 5_000)

      href = "/requests?backend[]=waste-live-backend&cache_miss=hit&via=waste&window=week"

      assert has_element?(
               view,
               ~s(#waste-cache-misses-table-row-hit a[data-row-link][href="#{href}"])
             )

      assert has_element?(
               view,
               ~s(#waste-breakdown-rows a[data-row-link][href="/requests?backend[]=waste-live-backend&interrupted=true&via=waste&window=week"])
             )

      overpay =
        Drill.to(
          {:requests,
           Filter.new(:requests)
           |> Filter.put({:backend, :in, ["waste-live-backend"]})
           |> Filter.put({:replay_overpay_usd, :gt, Decimal.new(0)})},
          %{window: :week, via: :waste}
        )

      assert has_element?(view, ~s(#waste-breakdown-rows a[data-row-link][href="#{overpay}"]))
      refute has_element?(view, "#waste-overpay")
      assert has_element?(view, "div#waste-total")

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#waste-cache-misses-table-row-hit a[data-row-link]") |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-cache_miss-hit", "Cache miss: Hit")
      assert has_element?(requests, "#filter-chip-backend-waste-live-backend")

      [hit] =
        Repo.all(
          from r in RequestRecord,
            where: r.cache_miss_class == "hit",
            select: type(r.id, Ecto.UUID)
        )

      [cold] =
        Repo.all(
          from r in RequestRecord,
            where: r.cache_miss_class == "cold_start",
            select: type(r.id, Ecto.UUID)
        )

      assert has_element?(requests, "#requests-#{hit}")
      refute has_element?(requests, "#requests-#{cold}")
    end

    test "a derived conversation lands in the rows the classifier names", %{conn: conn} do
      settle_conversation!()

      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      # The first turn wrote 900 tokens and read nothing; the second read them
      # back. Those are the only two cells the report has, so every other row
      # stays at zero.
      assert row_text(view, "cold_start") =~ ~r/Cold start \D*1 \D*900/
      assert row_text(view, "hit") =~ ~r/Hit \D*1 \D*100/
      # Nothing is priced here, but only the hit replayed anything: the
      # money states its own unknown (UNPRICED, never zero) for requests whose
      # *waste* is unknown, and the cold start wasted nothing.
      assert row_text(view, "hit") =~ "UNPRICED"
      refute row_text(view, "cold_start") =~ "UNPRICED"
      assert row_text(view, "ttl_expiry") =~ ~r/ 0 /
      assert row_text(view, "prefix_change") =~ ~r/ 0 /
      assert row_text(view, "uncached") =~ ~r/ 0 /
      assert row_text(view, "unknown") =~ ~r/ 0 /

      assert has_element?(view, "#waste-cache-misses-partition", "2 classified")
    end

    test "a request the window holds but derivation has not classified is counted apart",
         %{conn: conn} do
      settle_conversation!()
      Repo.update_all(from(r in RequestRecord), set: [cache_miss_class: nil])

      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      assert has_element?(view, "#waste-cache-misses-partition", "0 classified")
      assert has_element?(view, "#waste-cache-misses-partition", "2 more")
    end
  end

  describe "Waste and Findings link to each other" do
    test "each page names the other and carries its origin", %{conn: conn} do
      {:ok, waste, _html} = live(conn, ~p"/waste")

      assert has_element?(
               waste,
               "#waste-findings-link a[href='/efficiency?via=waste']",
               "Findings"
             )

      {:ok, findings, _html} = live(conn, ~p"/efficiency")

      assert has_element?(
               findings,
               "#efficiency-waste-link a[href='/waste?via=efficiency']",
               "Waste"
             )
    end
  end
end
