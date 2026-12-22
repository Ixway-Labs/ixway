defmodule IxwayWeb.CostPagesTest do
  @moduledoc """
  The savings and waste pages, and the one thing both of them must never do:
  state a number they cannot support.

  The savings page is the invoice, so its coverage has to be visible beside its
  total; the waste page's headline is "most of your spend was replay", which is
  a claim nobody should accept from a dashboard that will not show its
  arithmetic. Both are tested for the *absence* of a confident figure as much
  as for its presence.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.BillingFixtures, only: [setup_authority: 1]
  import Phoenix.LiveViewTest

  alias Ixway.{Observe, Repo}
  alias Ixway.Observe.{Derive, Envelope, RequestRecord}
  alias Ixway.Pricing.Table

  @model "cost-pages-model"

  setup :register_and_log_in_user

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _count} =
      Table.put_rows([
        price("input", "3.00"),
        price("output", "15.00"),
        price("cache_read", "0.30")
      ])

    :ok
  end

  defp price(usage_type, per_million) do
    %{
      pattern: @model,
      usage_type: usage_type,
      usd_per_million: Decimal.new(per_million),
      effective_from: ~U[2026-01-01 00:00:00Z],
      provenance: "catalog"
    }
  end

  defp settle!(prompt, usage, opts \\ []) do
    at = Keyword.get(opts, :at, DateTime.utc_now())

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: Keyword.get(opts, :requested_model, @model),
      resolved_model: @model,
      backend_id: "cost-pages-backend",
      interrupted: Keyword.get(opts, :interrupted, false),
      usage_override: usage,
      session: %{
        id: "cost-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body:
        Jason.encode!(%{
          "model" => @model,
          "messages" => [%{"role" => "user", "content" => prompt}]
        }),
      egress_path: :passthrough
    })
  end

  defp derive_all! do
    Observe.sync()

    Repo.all(from r in RequestRecord, order_by: r.requested_at, select: type(r.id, Ecto.UUID))
    |> Enum.each(&Derive.perform(%Oban.Job{args: %{"request_id" => &1}}))
  end

  describe "the waste page" do
    test "renders the partition it claims to render", %{conn: conn} do
      settle!("hello there, a first prompt", %{"input_tokens" => 1000, "output_tokens" => 100})
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/waste")
      html = render_async(view, 5_000)

      assert html =~ "waste-partition"
      assert has_element?(view, "main h1", "Waste")
      assert has_element?(view, "#waste-partition")
      # Every component of the identity is named on the page, not just the total.
      assert html =~ "attributable"
      assert html =~ "replay"
      assert html =~ "replay above cache-read rate"
      assert html =~ "Discarded output"
    end

    test "says so loudly when the money behind the waste is unknown", %{conn: conn} do
      # Waste needs a replay to exist at all, so this takes a conversation
      # rather than a single request: the second turn re-sends the first.
      settle!("a prompt", %{"input_tokens" => 1000, "output_tokens" => 100},
        at: DateTime.add(DateTime.utc_now(), -60, :second)
      )

      settle!("cancelled", %{"input_tokens" => 500, "output_tokens" => 40}, interrupted: true)
      Observe.sync()

      # The state every deployment predating price provenance is in.
      Repo.update_all(from(r in RequestRecord), set: [cost_line_items: nil])
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/waste")
      html = render_async(view, 5_000)

      assert has_element?(view, "#waste-unpriced-banner", "cannot price")
      assert has_element?(view, "#waste-unpriced-banner", "recorded no rates at all")
      # A $0 there would say the waste was free.
      refute html =~ "$0.00"
    end

    test "counts discarded output separately from the input partition", %{conn: conn} do
      settle!("cancelled", %{"input_tokens" => 100, "output_tokens" => 400}, interrupted: true)
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      # 400 output tokens at $15/million = $0.006, distinct from input cost.
      # It lives once, in the breakdown, at cents.
      assert has_element?(view, "#waste-breakdown-rows", "Discarded output")
      assert has_element?(view, "#waste-breakdown-rows", "$0.01")
      refute has_element?(view, "#waste-interrupted-tile")
    end

    test "switching the window costs no crash and re-reads", %{conn: conn} do
      settle!("a prompt", %{"input_tokens" => 100, "output_tokens" => 10})
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/waste")
      render_async(view, 5_000)

      assert view |> form("#waste-filters", %{"window" => "month"}) |> render_change() =~
               "waste-filters"

      assert_patch(view, "/waste?window=month")
      render_async(view, 5_000)

      assert view |> form("#waste-filters", %{"window" => "week"}) |> render_change() =~
               "waste-filters"

      assert_patch(view, "/waste")
      render_async(view, 5_000)
    end
  end

  describe "the savings page" do
    test "shows its coverage beside its total", %{conn: conn} do
      settle!("a prompt", %{"input_tokens" => 1000, "output_tokens" => 100})
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/savings")
      html = render_async(view, 5_000)

      assert has_element?(view, "#savings-gross")
      assert has_element?(view, "#savings-coverage")
      # The two figures the total is the difference of are the waterfall's bars,
      # not tiles.
      assert has_element?(view, "#savings-baseline")
      assert has_element?(view, "#savings-actual")
      assert html =~ "no baseline declared"
    end

    test "a period with nothing measurable says so rather than reporting zero", %{conn: conn} do
      # No baseline is declared in the test environment, and the request
      # names no model of its own to measure against (ADR-0270), so every row
      # is excluded — and "no measurement" must not render as "saved nothing".
      settle!("a prompt", %{"input_tokens" => 1000, "output_tokens" => 100}, requested_model: nil)
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(view, "#savings-nothing-measured", "Savings are unavailable")
      # The links name the settings area as its navigation does.
      assert has_element?(view, "#savings-nothing-measured a", "Model Pricing › Prices")
      assert has_element?(view, "#savings-nothing-measured a", "Model Pricing › Baseline")
      assert has_element?(view, "#savings-coverage-no-baseline")
      refute has_element?(view, "#savings-gross")
      refute has_element?(view, "#savings-mechanisms-panel")
    end

    test "a request served as it asked is measured: a saving of zero, not nothing", %{
      conn: conn
    } do
      # The requested basis (ADR-0270): priced at the model it asked for and
      # served by, so the saving is measured and is $0 by construction.
      settle!("a prompt", %{"input_tokens" => 1000, "output_tokens" => 100})
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      refute has_element?(view, "#savings-nothing-measured")
      assert has_element?(view, "#savings-gross")
      assert has_element?(view, "#savings-mechanisms-panel")
      assert has_element?(view, "#savings-basis-requested", "1 rows")

      body = get(conn, ~p"/savings/statement.csv").resp_body
      assert body =~ ~r/statement,saved_vs_baseline_usd,0(\.0+)?\n/
      # The statement's order and names. The items whose meaning changed were
      # renamed, so no old item id carries a new meaning.
      assert body =~ ~r/statement,saved_net_of_gateway_use_usd,0(\.0+)?\n/
      assert body =~ ~r/statement,saved_after_zero_floor_usd,0(\.0+)?\n/
      refute body =~ "saved_vs_baseline_floored_usd"
      refute body =~ "saved_vs_baseline_net_of_ixway_usd"
      assert body =~ "methodology,v4_rows,1\n"
    end

    test "names the chain rows an auditor would verify", %{conn: conn} do
      settle!("a prompt", %{"input_tokens" => 1000, "output_tokens" => 100})
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/savings")
      html = render_async(view, 5_000)

      assert has_element?(view, "#savings-chains")
      assert html =~ "mix ixway.verify_chain"
    end

    test "keeps the mechanism breakdown labelled approximate", %{conn: conn} do
      settle!("a prompt", %{"input_tokens" => 1000, "output_tokens" => 100})
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/savings")
      html = render_async(view, 5_000)

      assert html =~ "approximate"
      assert html =~ "never what the invoice is computed from"
    end

    test "the ixway-consumed netting line is on the statement", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      # Always rendered, zero or not: the reader learns the subtraction
      # exists before there is anything to subtract. With nothing measured the
      # tile row is replaced by the "unavailable" notice.
      assert has_element?(view, "#savings-ixway-consumed", "Gateway use")
      refute has_element?(view, "#savings-net")
    end
  end

  describe "the savings statement as a document" do
    test "prints its resolved period and downloads the same statement", %{conn: conn} do
      # Named no model and no baseline declared: nothing is measurable.
      settle!("a prompt", %{"input_tokens" => 1000, "output_tokens" => 100}, requested_model: nil)
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      today = Date.to_iso8601(Date.utc_today())
      # The period lives once, in the scope line.
      refute has_element?(view, "#savings-period")

      href =
        view
        |> element("a#savings-download")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")
        |> hd()

      # Absolute bounds, not the window's name: the file is the page.
      assert href =~ ~r"^/savings/statement\.csv\?from="
      assert href =~ "&to="

      conn = get(conn, href)
      assert response_content_type(conn, :csv)
      [disposition] = get_resp_header(conn, "content-disposition")
      assert disposition =~ ~r/ixway-savings-statement-\d{4}-\d{2}-\d{2}-to-#{today}\.csv/

      body = conn.resp_body
      assert body =~ "section,item,value\n"
      assert body =~ "period,status,provisional"
      assert body =~ "coverage,requests_in_period,1\n"
      # Nothing was measurable (no baseline in test): a blank, never a 0.
      assert body =~ "statement,saved_vs_baseline_usd,\n"
      assert body =~ "coverage,excluded_no_baseline_declared,1\n"
    end

    test "the headline has one name and a floored tile that says when it is the same", %{
      conn: conn
    } do
      settle!("a prompt", %{"input_tokens" => 1000, "output_tokens" => 100})
      derive_all!()

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(view, "#savings-gross", "Saved")
      # The floored tile is always there and says when flooring changed nothing.
      assert has_element?(view, "#savings-billable", "No zero floor applied")
      refute render(view) =~ "Gross saving"
      refute render(view) =~ "Estimated savings (zero floor)"
      refute render(view) =~ "Saved vs baseline"
    end

    test "an exclusion with a remedy links to it instead of drawing a dash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(
               view,
               ~s(a#savings-coverage-no-baseline-drill[href="/configure/pricing?tab=baseline#pricing-baseline"])
             )

      assert has_element?(
               view,
               ~s(a#savings-coverage-unpriced-baseline-drill[href="/configure/pricing#pricing-overrides"])
             )
    end
  end

  # Price approvals has its own workflow in Pricing. Savings omits a
  # billing notice or a way to /billing, hosted or not.
  describe "the savings page's billing notice" do
    setup :setup_authority

    test "a hosted deployment is not shown a billing alert", %{conn: conn} do
      Application.put_env(:ixway, Ixway.Billing.Authority, mode: :hosted, grants: %{})

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)
      refute has_element?(view, "#savings-billing-status")
      refute has_element?(view, ~s(a[href="/billing"]))
    end
  end

  describe "the fleet page's diversion panel" do
    test "says nothing diverted rather than implying capacity is fine", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/fleet")

      assert html =~ "Diversion cost"
      assert html =~ "Nothing diverted in this window"
    end

    test "puts the two recurring numbers side by side once something diverts", %{conn: conn} do
      Repo.insert_all("gateway_requests", [
        %{
          id: Ecto.UUID.bingenerate(),
          requested_at: DateTime.utc_now(),
          status: "ok",
          http_status: 200,
          cost_usd: Decimal.new("1.00"),
          unpriced: false,
          routing_decision: %{
            "attempts" => [
              %{
                "target" => %{"backend" => "page-local", "model" => "m"},
                "outcome" => %{"kind" => "diverted", "inflight" => 1, "limit" => 1}
              }
            ]
          },
          idempotency_key: :crypto.hash(:sha256, "page-divert"),
          chain_id: "page-divert",
          chain_seq: 1,
          row_hash: :crypto.hash(:sha256, "page-divert-row"),
          hash_version: 1,
          inserted_at: DateTime.utc_now()
        }
      ])

      {:ok, view, html} = live(conn, ~p"/fleet")

      assert has_element?(view, ".masu-row:has(#fleet-diversion-row-page-local)")
      # No cost model declared for that backend, so the verdict must abstain.
      assert html =~ "cannot tell"

      # ADR-0064: the diverted requests are routing decisions with that
      # outcome on this backend, over the week the panel measures.
      href = "/routing?backend=page-local&outcome=diverted&via=backends&window=week"
      assert has_element?(view, ~s(#diversion-page-local-decisions[href="#{href}"]))

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#diversion-page-local-decisions") |> render_click()

      {:ok, routing, _html} = live(conn, to)
      assert has_element?(routing, "#filter-chip-backend-page-local", "Backend: page-local")
      assert has_element?(routing, "#filter-chip-outcome-diverted", "Outcome: Diverted")
      assert has_element?(routing, ~s(#scope-via[href="/fleet?window=week"]), "Providers")
    end
  end

  describe "the fleet page's displacement panel" do
    test "says nothing measurable rather than reporting a zero cost", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/fleet")

      assert html =~ "Displacement"
      assert html =~ "Nothing measurable yet"
    end

    test "reports added wait once a backend has an uncontended baseline", %{conn: conn} do
      now = DateTime.utc_now()

      for depth <- [0, 0, 1] do
        Observe.emit(%Envelope{
          ingress_dialect: :anthropic,
          method: "POST",
          path: "/v1/messages",
          requested_at: now,
          first_byte_at: DateTime.add(now, 1000 + depth * 2000, :millisecond),
          completed_at: DateTime.add(now, 3000, :millisecond),
          status: :ok,
          http_status: 200,
          stream: true,
          requested_model: @model,
          resolved_model: @model,
          backend_id: "queued-backend",
          inflight_at_dispatch: depth,
          session: %{
            id: "disp-#{System.unique_integer([:positive])}",
            agent_id: nil,
            parent: nil,
            source: "client_header"
          },
          request_body: ~s({"model":"#{@model}","messages":[]}),
          egress_path: :passthrough
        })
      end

      Observe.sync()

      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(view, ".masu-row:has(#fleet-displacement-row-queued-backend)", "2.0s")
    end
  end
end
