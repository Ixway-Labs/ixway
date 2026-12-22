defmodule IxwayWeb.SavingsLiveTest do
  @moduledoc """
  The request-shaping section of the savings statement: the per-family
  savings rendered with the method that produced each figure, and the line
  that keeps it out of the invoice.

  The statement itself is covered by `IxwayWeb.CostPagesTest`. What this file
  owns is that a shaped, derived row lands in the family table labeled as an
  estimate when that is what it is, and that the section is honest about
  having nothing to show.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.Drill

  setup :register_and_log_in_user

  describe "the sidecar holdout panel" do
    test "is absent when neither arm recorded a request", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      refute has_element?(view, "#savings-holdout")
    end

    test "appears once an arm has traffic, narrowed by the page's filter", %{conn: conn} do
      seed_sidecar_row("holdout-backend")
      seed_sidecar_row("other-backend")

      {:ok, view, _html} = live(conn, ~p"/savings?backend=holdout-backend")
      render_async(view, 5_000)

      assert has_element?(view, "#savings-holdout")
      assert has_element?(view, "#savings-holdout-insufficient", "Sidecar: 1 requests")

      view |> element("#filter-chip-backend-holdout-backend-remove") |> render_click()
      assert_patch(view, "/savings")
      render_async(view, 5_000)
      assert has_element?(view, "#savings-holdout-insufficient", "Sidecar: 2 requests")
    end

    defp seed_sidecar_row(backend_id) do
      seq = System.unique_integer([:positive])

      Repo.insert_all("gateway_requests", [
        %{
          id: Ecto.UUID.bingenerate(),
          session_id: "holdout-#{seq}",
          session_source: "client_header",
          requested_model: "holdout-model",
          resolved_model: "holdout-model",
          backend_id: backend_id,
          request_class: "main",
          status: "ok",
          http_status: 200,
          requested_at: DateTime.utc_now(),
          unpriced: true,
          interrupted: false,
          policy_source: "sidecar",
          idempotency_key: :crypto.hash(:sha256, "holdout-key-#{seq}"),
          chain_id: "holdout-#{seq}",
          chain_seq: seq,
          row_hash: :crypto.hash(:sha256, "holdout-row-#{seq}"),
          hash_version: 1,
          inserted_at: DateTime.utc_now()
        }
      ])
    end
  end

  describe "the request-shaping section" do
    test "says so when nothing was shaped", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(view, "#savings-shaping")
      assert has_element?(view, "#savings-shaping-empty")

      for family <- Ixway.Shape.family_names() do
        assert has_element?(view, "#shaping-family-#{family}", "No compression was recorded for")
      end

      refute has_element?(view, "#savings-shaping-families")
      assert has_element?(view, "#savings-shaping-disclaimer", "not invoice lines")
    end

    test "a family link shows its own empty result", %{conn: conn} do
      {:ok, view, _} = live(conn, IxwayWeb.Drill.to({:shaping_family, "diff"}))
      render_async(view)

      assert has_element?(
               view,
               "#shaping-family-diff:not(.hidden)",
               "No compression was recorded"
             )

      refute has_element?(view, "#savings-shaping-empty")
    end

    test "renders a derived shaped row by family, labeled as the estimate it is", %{conn: conn} do
      seed_shaped(family: "test_squeeze", method: "estimated", tokens: {40, 30}, usd: "0.00003")

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(view, "#savings-shaping-families")
      assert has_element?(view, "#shaping-family-test_squeeze", "test_squeeze")
      assert has_element?(view, "#shaping-family-diff", "No compression was recorded for")
      # The row keeps the anchor `Drill.to({:shaping_family, name})` lands on.
      assert has_element?(
               view,
               "#savings-shaping-families-row-test_squeeze #shaping-family-test_squeeze"
             )

      assert has_element?(
               view,
               ".masu-row:has(#savings-shaping-families-row-test_squeeze) .badge",
               "estimated"
             )

      refute has_element?(
               view,
               ".masu-row:has(#savings-shaping-families-row-test_squeeze) .badge",
               "measured"
             )

      assert has_element?(view, ".masu-row:has(#savings-shaping-families-row-test_squeeze)", "10")
      assert has_element?(view, "#savings-shaping-disclaimer", "not invoice lines")
    end

    test "a measured family is labeled measured, and an unpriced one says how many blocks",
         %{conn: conn} do
      seed_shaped(family: "fold_measured", method: "measured", tokens: {40, 30}, usd: "0.00003")
      seed_shaped(family: "fold_unpriced", method: "estimated", tokens: {20, 10}, usd: nil)

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(
               view,
               ".masu-row:has(#savings-shaping-families-row-fold_measured) .badge",
               "measured"
             )

      assert has_element?(
               view,
               ".masu-row:has(#savings-shaping-families-row-fold_unpriced) .badge",
               "estimated"
             )

      assert has_element?(
               view,
               ".masu-row:has(#savings-shaping-families-row-fold_unpriced)",
               "1 of 1 blocks unpriced"
             )
    end

    test "the period selects the window", %{conn: conn} do
      seed_shaped(
        family: "fold_old",
        method: "estimated",
        tokens: {40, 30},
        usd: nil,
        requested_at: DateTime.add(DateTime.utc_now(), -45 * 24 * 3600, :second)
      )

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)
      refute has_element?(view, "#savings-shaping-families-row-fold_old")

      # 90d is no preset on a Money page; a link that carries it still reads it.
      {:ok, view, _html} = live(conn, ~p"/savings?window=quarter")
      render_async(view, 5_000)
      assert has_element?(view, "#filter-window-quarter[checked]")
      assert has_element?(view, "#savings-shaping-families-row-fold_old")
    end
  end

  describe "the filter is the URL" do
    test "a key narrows the statement and the shaping rollup alike, and the chip names it", %{
      conn: conn
    } do
      key = seed_shaped(family: "fold_mine", method: "estimated", tokens: {40, 30}, usd: nil)
      _other = seed_shaped(family: "fold_theirs", method: "estimated", tokens: {40, 30}, usd: nil)

      {:ok, view, _html} = live(conn, ~p"/savings?key=#{key}")
      render_async(view, 5_000)

      assert has_element?(view, "#filter-chip-key-#{key}", "Key: #{key}")
      assert has_element?(view, "#savings-shaping-families-row-fold_mine")
      refute has_element?(view, "#savings-shaping-families-row-fold_theirs")
      assert has_element?(view, "#savings-coverage td", "1")

      # The chip's ✕ patches the URL without it, and the other key returns.
      view |> element("#filter-chip-key-#{key}-remove") |> render_click()
      assert_patch(view, "/savings")
      render_async(view, 5_000)
      assert has_element?(view, "#savings-shaping-families-row-fold_theirs")
    end

    test "a dimension the page cannot apply is an ignored chip, never a silent slice", %{
      conn: conn
    } do
      seed_shaped(family: "fold_a", method: "estimated", tokens: {40, 30}, usd: nil)

      {:ok, view, _html} = live(conn, ~p"/savings?colour=red&archetype=debug_loop")
      render_async(view, 5_000)

      assert has_element?(view, "#filter-ignored-colour", "ignored colour=red")
      assert has_element?(view, "#filter-ignored-archetype")
      assert has_element?(view, "#savings-shaping-families-row-fold_a")
    end

    # ADR-0064: the coverage rows the ledger can spell drill to it under
    # this page's chips; the ones it cannot say so; a chain opens the rest
    # of itself.
    test "coverage rows and chains open the ledger under the statement's chips", %{
      conn: conn
    } do
      key = seed_shaped(family: "fold_a", method: "estimated", tokens: {40, 30}, usd: nil)
      other = seed_shaped(family: "fold_b", method: "estimated", tokens: {40, 30}, usd: nil)

      {:ok, view, _html} = live(conn, ~p"/savings?key=#{key}")
      render_async(view, 5_000)

      assert has_element?(
               view,
               ~s(#savings-coverage-requests-drill[href="/requests?key=#{key}&via=savings&window=week"])
             )

      assert has_element?(
               view,
               ~s(#savings-coverage-unpriced-actual-drill[href="/requests?cost=unpriced&key=#{key}&via=savings&window=week"])
             )

      # A saving on both sides is `saving_usd` present, in the customer's
      # traffic — a predicate the ledger can spell now.
      billable = Drill.to({:requests, billable_filter(key)}, %{via: :savings})
      assert has_element?(view, ~s(a#savings-coverage-billable-drill[href="#{billable}"]))
      # The ledger cannot list an unpriced baseline, so the row points at
      # its remedy — a price for the baseline model — instead of a dash.
      assert has_element?(
               view,
               ~s(a#savings-coverage-unpriced-baseline-drill[href="/configure/pricing#pricing-overrides"])
             )

      [chain] =
        Repo.all(
          from(r in "gateway_requests",
            join: k in "virtual_keys",
            on: k.id == r.virtual_key_id,
            where: k.name == ^key,
            select: r.chain_id
          )
        )

      href = "/requests?chain=#{chain}&key=#{key}&via=savings&window=week"

      assert has_element?(
               view,
               ~s([id="savings-chains-row-#{chain}"] a[data-row-link][href="#{href}"])
             )

      {:error, {:live_redirect, %{to: to}}} =
        view |> element(~s([id="savings-chains-row-#{chain}"] a[data-row-link])) |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-chain-#{chain}")
      assert has_element?(requests, "#filter-chip-key-#{key}")
      assert has_element?(requests, "#requests-table tbody tr")
      refute has_element?(requests, "#requests-table td", other)
    end

    test "a drill lands with its window and its way back", %{conn: conn} do
      key = seed_shaped(family: "fold_a", method: "estimated", tokens: {40, 30}, usd: nil)
      filter = Filter.put(Filter.new(:requests), {:key, :eq, key})
      href = Drill.to({:savings, filter}, %{window: :quarter, via: :spend})

      {:ok, view, _html} = live(conn, href)
      render_async(view, 5_000)

      assert has_element?(view, "#filter-chip-key-#{key}")
      assert has_element?(view, "#filter-window-quarter[checked]")
      assert has_element?(view, ~s(#scope-via[href="/spend?window=quarter"]), "Spend")
    end
  end

  # The statement's rows, spelled for `/requests`: this page's week, the
  # key, a saving present, and the labeler's own classes netted out.
  defp billable_filter(key) do
    Filter.new(:requests)
    |> Map.put(:time_range, %{window: :week, from: nil, to: nil})
    |> then(&if(key, do: Filter.put(&1, {:key, :eq, key}), else: &1))
    |> Filter.put({:saving_usd, :exists, true})
    |> Filter.put({:request_class, :nin, Eligibility.self_traffic_classes()})
  end

  # Whether the ledger lists a seeded row. Both fixtures assert a session id
  # equal to their key's name, and the ledger's session cell carries it
  # whole in its title — the visible chip is truncated.
  defp listed?(view, name), do: has_element?(view, ~s(#requests-table [title="#{name}"]))

  # ADR-0064 §2.8: the money tiles open the rows they sum; a mechanism
  # row opens exactly the requests its CASE counted; a
  # family row opens the shaped requests one of its blocks folded. Each
  # landing carries the clause as a chip and leaves the other rows behind.
  # ADR-0270: a window can sum rows priced against each request's own model
  # and rows priced against the declared one, and the page says which.
  test "the statement names what its rows were priced against", %{conn: conn} do
    seed_saved(
      model: "cheap-model",
      baseline: "dear-model",
      counterfactual: %{
        "methodology_version" => 4,
        "inputs" => %{"baseline_basis" => "requested"}
      }
    )

    seed_saved(
      model: "cheap-model",
      baseline: "dear-model",
      counterfactual: %{"methodology_version" => 3, "inputs" => %{}}
    )

    {:ok, view, _html} = live(conn, ~p"/savings")
    render_async(view, 5_000)

    assert has_element?(view, "#savings-basis-requested", "the model asked for — 1 rows")
    assert has_element?(view, "#savings-basis-declared_override", "declared model — 1 rows")
  end

  describe "the statement drills to the ledger" do
    test "every tile opens the rows with a saving on both sides", %{conn: conn} do
      saved = seed_saved(cost_basis: "list", model: "cheap-model", baseline: "dear-model")
      shaped_only = seed_shaped(family: "fold_a", method: "estimated", tokens: {40, 30}, usd: nil)

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      href = Drill.to({:requests, billable_filter(nil)}, %{via: :savings})

      for tile <- ~w(savings-gross savings-net savings-billable) do
        assert has_element?(view, ~s(a##{tile}[href="#{href}"]))
      end

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#savings-gross") |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-saving-true", "Saving: any")
      refute has_element?(requests, "#filter-invalid")
      assert listed?(requests, saved)
      refute listed?(requests, shaped_only)
    end

    test "a mechanism row opens the requests its CASE counted", %{conn: conn} do
      diverted = seed_saved(cost_basis: "amortized_node", model: "local-model", baseline: "dear")
      substituted = seed_saved(cost_basis: "list", model: "cheap-model", baseline: "dear-model")
      same_rate = seed_saved(cost_basis: "list", model: "dear-model", baseline: "dear-model")

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(view, "#savings-mechanisms-row-local_diversion a[data-row-link]")

      {:error, {:live_redirect, %{to: to}}} =
        view
        |> element("#savings-mechanisms-row-local_diversion a[data-row-link]")
        |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-mechanism-local_diversion", "Local diversion")
      refute has_element?(requests, "#filter-invalid")
      assert listed?(requests, diverted)
      refute listed?(requests, substituted)
      refute listed?(requests, same_rate)

      {:ok, requests, _html} = live(conn, ~p"/requests?mechanism=rate_difference&window=month")
      assert listed?(requests, same_rate)
      refute listed?(requests, diverted)
    end

    test "the lead waterfall runs from baseline to spend through each mechanism", %{conn: conn} do
      seed_saved(cost_basis: "amortized_node", model: "local-model", baseline: "dear")

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(view, "#savings-mechanisms-viz-chart #savings-waterfall", "Baseline")
      assert has_element?(view, "#savings-waterfall", "Diverted to local hardware")
      assert has_element?(view, "#savings-waterfall", "Spend")
      assert has_element?(view, "#savings-mechanisms-viz-table #savings-mechanisms")
      assert has_element?(view, ~s(#savings-waterfall a[href*="mechanism=local_diversion"]))
    end

    test "the ledger evidence sits collapsed at the foot of the page", %{conn: conn} do
      seed_saved(cost_basis: "list", model: "cheap-model", baseline: "dear-model")

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      assert has_element?(view, "details#savings-ledger-evidence:not([open]) #savings-chains")
      refute render(view) =~ "Auditable against"
    end

    test "a shaping family row opens the requests it folded a block of", %{conn: conn} do
      mine = seed_shaped(family: "fold_mine", method: "estimated", tokens: {40, 30}, usd: nil)
      theirs = seed_shaped(family: "fold_theirs", method: "estimated", tokens: {40, 30}, usd: nil)

      {:ok, view, _html} = live(conn, ~p"/savings")
      render_async(view, 5_000)

      href = "/requests?shape_family=fold_mine&via=savings&window=week"

      assert has_element?(
               view,
               ~s(#savings-shaping-families-row-fold_mine a[data-row-link][href="#{href}"])
             )

      {:error, {:live_redirect, %{to: to}}} =
        view
        |> element("#savings-shaping-families-row-fold_mine a[data-row-link]")
        |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-shape_family-fold_mine", "fold_mine")
      refute has_element?(requests, "#filter-invalid")
      assert listed?(requests, mine)
      refute listed?(requests, theirs)
    end
  end

  describe "three fixed tiles, the variants saying when they differ" do
    test "the common case shows three tiles, the later two saying they are the same", %{
      conn: conn
    } do
      seed_saved(cost_basis: "list", model: "cheap-model", baseline: "dear-model")

      view = statement(conn)

      assert has_element?(view, "#savings-gross", "Saved")
      assert has_element?(view, "#savings-net", "No gateway use to subtract")
      assert has_element?(view, "#savings-billable", "No zero floor applied")
    end

    test "a losing period shows gross and floored with different values", %{conn: conn} do
      seed_saved(cost_basis: "list", model: "m", baseline: "b", saving: "-0.20")

      view = statement(conn)

      assert has_element?(view, "#savings-gross", "0.20")
      assert has_element?(view, "#savings-gross", "A loss")
      assert has_element?(view, "#savings-billable", "A loss counted as zero")
      refute has_element?(view, "#savings-billable", "0.20")
    end

    test "extraction spend that changes the figure shows the net tile", %{conn: conn} do
      seed_saved(cost_basis: "list", model: "m", baseline: "b")
      seed_saved(class: "ixway_ask", cost: "0.05", saving: nil)

      view = statement(conn)

      assert has_element?(view, "#savings-billable", "No zero floor applied")
      assert has_element?(view, "#savings-net", "Saved, net of gateway use")
      assert has_element?(view, "#savings-net", "$0.15")
    end

    test "own-use spend of zero changes nothing and the net says so", %{conn: conn} do
      seed_saved(cost_basis: "list", model: "m", baseline: "b")
      seed_saved(class: "ixway_ask", cost: "0", saving: nil)

      view = statement(conn)

      assert has_element?(view, "#savings-billable", "No zero floor applied")
      assert has_element?(view, "#savings-net", "Same as Saved")
    end

    # The statement's order: subtract own use, then floor. Before,
    # this page floored first and called the result net, so this period read
    # a net of $0.00 where a statement reads −$7.00.
    test "a loss with own use shows the unfloored net, then the floor", %{conn: conn} do
      seed_saved(cost_basis: "list", model: "m", baseline: "b", cost: "5.30", saving: "-5.00")
      seed_saved(class: "ixway_ask", cost: "2.00", saving: nil)

      view = statement(conn)

      assert has_element?(view, "#savings-gross", "−$5.00")
      assert has_element?(view, "#savings-net", "Saved, net of gateway use")
      assert has_element?(view, "#savings-net", "−$7.00")
      assert has_element?(view, "#savings-billable", "Saved, after the zero floor")
      assert has_element?(view, "#savings-billable", "$0.00")
      refute render(view) =~ "savings-net-hint"

      # The download carries the same three figures under the renamed items.
      body = get(conn, ~p"/savings/statement.csv").resp_body
      assert body =~ "statement,saved_vs_baseline_usd,-5.00\n"
      assert body =~ "statement,saved_net_of_gateway_use_usd,-7.00\n"
      assert body =~ "statement,saved_after_zero_floor_usd,0\n"
    end

    test "a profitable period with own use shows Saved and the net only", %{conn: conn} do
      seed_saved(cost_basis: "list", model: "m", baseline: "b", cost: "0.10", saving: "10.00")
      seed_saved(class: "ixway_ask", cost: "3.00", saving: nil)

      view = statement(conn)

      assert has_element?(view, "#savings-gross", "$10.00")
      assert has_element?(view, "#savings-net", "$7.00")
      assert has_element?(view, "#savings-billable", "No zero floor applied")
    end

    test "unpriced own use makes the net unknown and keeps its place", %{conn: conn} do
      seed_saved(cost_basis: "list", model: "m", baseline: "b", saving: "-0.20")
      seed_saved(class: "ixway_ask", cost: nil, unpriced: true, saving: nil)

      view = statement(conn)

      assert has_element?(view, "#savings-gross", "−$0.20")
      assert has_element?(view, "#savings-net", "—")
      assert has_element?(view, "#savings-ixway-consumed", "UNPRICED")
    end

    test "baseline cost and spend are the waterfall's bars, not tiles", %{conn: conn} do
      seed_saved(cost_basis: "list", model: "m", baseline: "b")

      view = statement(conn)

      assert has_element?(view, "#savings-baseline")
      assert has_element?(view, "#savings-actual")
    end
  end

  defp statement(conn) do
    {:ok, view, _html} = live(conn, ~p"/savings")
    render_async(view, 5_000)
    view
  end

  # One settled row with a saving on both sides — what ADR-0009's pricing
  # leaves behind — under its own key, so the ledger can tell it apart.
  defp seed_saved(opts) do
    unique = System.unique_integer([:positive])
    {:ok, key, _token} = Keys.create_key(%{name: "savings-saved-#{unique}"})

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.bingenerate(),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "savings-saved-#{unique}",
        session_source: "client_header",
        derived_at: DateTime.utc_now(),
        resolved_model: opts[:model],
        baseline_model: opts[:baseline],
        counterfactual: opts[:counterfactual],
        cost_basis: opts[:cost_basis],
        status: "ok",
        requested_at: DateTime.utc_now(),
        usage: %{"input_tokens" => 100, "output_tokens" => 5},
        request_class: Keyword.get(opts, :class, "main"),
        in_thread: true,
        unpriced: Keyword.get(opts, :unpriced, false),
        cost_usd: saving_decimal(Keyword.get(opts, :cost, "0.10")),
        baseline_cost_usd: Decimal.new("0.30"),
        saving_usd: saving_decimal(Keyword.get(opts, :saving, "0.20")),
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "savings-saved-#{unique}"),
        chain_id: "savings-saved-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "savings-saved-row-#{unique}"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      }
    ])

    key.name
  end

  defp saving_decimal(nil), do: nil
  defp saving_decimal(value), do: Decimal.new(value)

  # One shaped, derived row with its savings already measured — what
  # `Ixway.Observe.ShapeSavings.compute/2` leaves behind, seeded directly so
  # the page is tested against the columns and not the derivation.
  defp seed_shaped(opts) do
    unique = System.unique_integer([:positive])
    {:ok, key, _token} = Keys.create_key(%{name: "savings-live-#{unique}"})
    {before, after_} = opts[:tokens]
    usd = opts[:usd]

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.bingenerate(),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "savings-live-#{unique}",
        session_source: "client_header",
        derived_at: DateTime.utc_now(),
        resolved_model: "savings-live-model",
        status: "ok",
        requested_at: Keyword.get(opts, :requested_at, DateTime.utc_now()),
        usage: %{"input_tokens" => 100, "output_tokens" => 5},
        request_class: "main",
        in_thread: true,
        unpriced: is_nil(usd),
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "savings-live-#{unique}"),
        chain_id: "savings-live-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "savings-live-row-#{unique}"),
        hash_version: 1,
        shape_arm: "shape",
        shape_outcome: "shaped",
        shape_tokens_saved: before - after_,
        shape_savings_method: opts[:method],
        shape_usd_saved: usd && Decimal.new(usd),
        shape_detail: %{
          "candidates" => 1,
          "elapsed_us" => 10,
          "savings" => %{
            "basis" => "capture",
            "tier_basis" => "approximate",
            "pricing" => if(usd, do: "priced", else: "unpriced")
          },
          "blocks" => [
            %{
              "message_index" => 0,
              "block_index" => 0,
              "kind" => "string",
              "family" => opts[:family],
              "bytes_before" => 100,
              "bytes_after" => 70,
              "tokens_before" => before,
              "tokens_after" => after_,
              "method" => opts[:method],
              "tier" => "input",
              "usd" => usd
            }
          ]
        },
        inserted_at: DateTime.utc_now()
      }
    ])

    :ok

    key.name
  end
end
