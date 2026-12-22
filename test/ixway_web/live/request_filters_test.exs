defmodule IxwayWeb.RequestFiltersTest do
  @moduledoc """
  The requests page's filters, which are the only way to find anything once
  the ledger is more than a screen tall.

  The cost filter carries a product rule rather than a preference: an unknown
  cost is not zero, so UNPRICED is a first-class state and a filter *value*
  rather than a range bound. `min: 0` must not sweep unpriced rows in,
  and a priced range must not report a row whose cost is unknown as satisfying
  a bound.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, RequestRecord}
  alias Ixway.Org
  alias Ixway.Pricing.Table
  alias Ixway.Repo

  setup :register_and_log_in_user

  # The backend chips render from the registry's declared topology (not from a
  # ledger scan — see `Ledger.known_backends/0`), so the backends the corpus
  # uses have to be declared for their chip checkboxes to exist at all.
  setup do
    config = Application.get_env(:ixway, Ixway.Gateway, [])

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(config, :backends, [
        %{id: "alpha", dialect: :anthropic, base_url: "http://localhost:0"},
        %{id: "beta", dialect: :anthropic, base_url: "http://localhost:0"},
        %{id: "gamma", dialect: :anthropic, base_url: "http://localhost:0"}
      ])
    )

    :ok = Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, config)
      :ok = Registry.reload()
    end)

    :ok
  end

  setup do
    on_exit(&Observe.sync/0)

    {:ok, _n} =
      Table.put_rows([
        %{
          pattern: "priced-model",
          usage_type: "input",
          usd_per_million: "1000",
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: "priced-model",
          usage_type: "output",
          usd_per_million: "1000",
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    Table.refresh()

    # Three rows: two priced at different costs on different backends, one
    # unpriced because no price row matches its model.
    emit(session: "cheap", backend: "alpha", model: "priced-model", input: 10, output: 1)
    emit(session: "dear", backend: "beta", model: "priced-model", input: 5000, output: 500)
    emit(session: "unknown", backend: "gamma", model: "no-price-for-this", input: 100, output: 10)
    Observe.sync()

    :ok
  end

  defp emit(opts) do
    model = Keyword.fetch!(opts, :model)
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
      session: %{
        id: Keyword.fetch!(opts, :session),
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"#{model}","messages":[]}),
      response_body:
        ~s({"usage":{"input_tokens":#{opts[:input]},"output_tokens":#{opts[:output]}}}),
      requested_model: model,
      resolved_model: model,
      backend_id: Keyword.fetch!(opts, :backend),
      egress_path: :passthrough
    })
  end

  defp sessions_shown(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#requests-rows tr td:nth-child(3) a")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    |> Enum.sort()
  end

  describe "backend multi-select" do
    test "no selection means every backend, not none", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/requests")

      assert sessions_shown(html) == ~w(cheap dear unknown)
    end

    test "one backend narrows to it", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/requests?backend_id[]=alpha")

      assert sessions_shown(html) == ~w(cheap)
    end

    test "two backends show the union, which a single select could not express", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/requests?backend_id[]=alpha&backend_id[]=gamma")

      assert sessions_shown(html) == ~w(cheap unknown)
    end

    test "the selection survives a filter change", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?backend_id[]=alpha&backend_id[]=beta")

      html =
        view
        |> form("#request-filters", %{"backend" => ["alpha", "beta"], "status" => ["ok"]})
        |> render_change()

      assert sessions_shown(html) == ~w(cheap dear)
    end
  end

  describe "cost filtering" do
    test "unpriced is selectable and finds only unpriced rows", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/requests?cost=unpriced")

      assert sessions_shown(html) == ~w(unknown)
      assert html =~ "UNPRICED"
    end

    test "a minimum excludes cheaper rows", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/requests?cost=priced&cost_min=1")

      assert sessions_shown(html) == ~w(dear)
    end

    test "a maximum excludes dearer rows", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/requests?cost=priced&cost_max=1")

      assert sessions_shown(html) == ~w(cheap)
    end

    test "a range with a zero minimum still excludes unpriced rows", %{conn: conn} do
      # The rule that makes UNPRICED a value rather than a bound. A row whose
      # cost is unknown does not satisfy "costs at least nothing" — treating
      # it as $0 is the failure this filter must not reintroduce.
      {:ok, _view, html} = live(conn, ~p"/requests?cost=priced&cost_min=0")

      refute "unknown" in sessions_shown(html)
      assert sessions_shown(html) == ~w(cheap dear)
    end

    test "a half-typed bound does not blank the table", %{conn: conn} do
      # phx-change fires on every keystroke, so an unparseable value has to
      # mean "not a bound yet" rather than "match nothing".
      {:ok, _view, html} = live(conn, ~p"/requests?cost=priced&cost_min=.")

      assert sessions_shown(html) == ~w(cheap dear)
    end

    test "the range inputs appear only for a dollar range", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests")
      refute has_element?(view, "#filter-cost-min")
      refute has_element?(view, "#filter-cost-max")
      {:ok, priced, _html} = live(conn, ~p"/requests?cost=priced")
      assert has_element?(priced, "#filter-cost-min")
      refute has_element?(priced, "#filter-cost-min[disabled]")
    end
  end

  describe "the time window" do
    test "defaults to the last week, and a wider preset reaches older rows", %{conn: conn} do
      # A row eight days old is outside the default window and inside `all`.
      emit(
        session: "ancient",
        backend: "alpha",
        model: "priced-model",
        input: 1,
        output: 1,
        at: DateTime.add(DateTime.utc_now(), -8, :day)
      )

      Observe.sync()

      {:ok, _view, html} = live(conn, ~p"/requests")
      refute html =~ "ancient"

      {:ok, view, html} = live(conn, ~p"/requests?window=all")
      assert html =~ "ancient"
      assert has_element?(view, "#filter-window-all[checked]")

      # `element/2` rather than `form/3`: the latter checks every key against
      # an input, and `_target` is LiveView's own note of which one changed.
      view
      |> element("#request-filters")
      |> render_change(%{"window" => "day", "_target" => ["window"]})

      assert_patch(view, ~p"/requests?window=day")
    end

    test "All is not a preset of the list, but an incoming window=all link opens and shows it",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests")
      refute has_element?(view, "#filter-window-all")
      for id <- ~w(hour day week month), do: assert(has_element?(view, "#filter-window-#{id}"))

      {:ok, view, _html} = live(conn, ~p"/requests?window=all")
      assert has_element?(view, "#filter-window-all[checked]")
      assert has_element?(view, "#filter-window-week:not([checked])")
      assert has_element?(view, ".page-scope", "All")
    end

    test "the scope line is the shared one: short window, grouped total, read time", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/requests")
      line = view |> element(".page-scope") |> render()
      assert line =~ ~r/7d · [\d,]+ requests · read /
      refute line =~ "newest first"
    end

    test "an absolute range arrives as a chip and is removable", %{conn: conn} do
      from = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)
      {:ok, view, html} = live(conn, ~p"/requests?#{[from: DateTime.to_iso8601(from)]}")

      assert has_element?(view, "#filter-chip-window", "Since")
      assert html =~ "cheap"

      view |> element("#filter-chip-window-remove") |> render_click()
      assert_patch(view, ~p"/requests")
    end
  end

  describe "people and units (ADR-0065)" do
    setup do
      {:ok, key, _token} = Keys.create_key(%{name: "team-key"})
      Org.ensure_key_principals()
      {:ok, ann} = Org.create_principal(%{kind: "human", display_name: "Ann"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: ann.id, kind: "account_uuid", value: "acct-ann"})

      {:ok, unit} = Org.create_unit(%{name: "Platform", kind: "team"})
      {:ok, _} = Org.create_membership(%{principal_id: ann.id, org_unit_id: unit.id})

      # Ann asserted herself on the team key; the dear request is the team
      # key's own; the unpriced one carried no identity at all.
      Repo.update_all(
        from(r in RequestRecord, where: r.session_id == "cheap"),
        set: [virtual_key_id: key.id, account_uuid: "acct-ann"]
      )

      Repo.update_all(
        from(r in RequestRecord, where: r.session_id == "dear"),
        set: [virtual_key_id: key.id]
      )

      %{ann: ann.id, unit: unit.id}
    end

    test "a person narrows to their requests and the chip names them", %{conn: conn, ann: ann} do
      {:ok, view, html} = live(conn, ~p"/requests?principal=#{ann}")

      assert sessions_shown(html) == ~w(cheap)
      assert has_element?(view, "#filter-chip-principal-#{ann}", "Person: Ann")
      refute has_element?(view, "#filter-chip-principal-#{ann}", ann)
    end

    test "a unit is its members, and unattributed is the remainder", %{conn: conn, unit: unit} do
      {:ok, _view, html} = live(conn, ~p"/requests?org_unit=#{unit}")
      assert sessions_shown(html) == ~w(cheap)

      {:ok, view, html} = live(conn, ~p"/requests?principal=unattributed")
      assert sessions_shown(html) == ~w(unknown)
      assert has_element?(view, "#filter-chip-principal-unattributed", "Person: Unattributed")
    end

    test "the person select offers the roster and the unattributed remainder", %{
      conn: conn,
      ann: ann
    } do
      {:ok, view, _html} = live(conn, ~p"/requests")

      assert has_element?(view, ~s(#filter-principal option[value="#{ann}"]), "Ann")
      assert has_element?(view, ~s(#filter-principal option[value="unattributed"]))
    end
  end

  describe "the ledger's older spellings" do
    test "errors_only=true reads as status is not ok", %{conn: conn} do
      Repo.update_all(
        from(r in "gateway_requests", where: r.session_id == "unknown"),
        set: [status: "upstream_error", http_status: 502]
      )

      {:ok, view, html} = live(conn, ~p"/requests?errors_only=true")

      assert sessions_shown(html) == ~w(unknown)
      assert has_element?(view, "#filter-chip-status-ok", "Status ≠ OK")
    end

    test "a chain narrows to the rows written on it", %{conn: conn} do
      Repo.update_all(
        from(r in "gateway_requests", where: r.session_id == "dear"),
        set: [chain_id: "other-chain"]
      )

      {:ok, view, html} = live(conn, ~p"/requests?chain=other-chain")

      assert sessions_shown(html) == ~w(dear)
      assert has_element?(view, "#filter-chip-chain-other-chain")
    end
  end

  describe "chips and the banner" do
    test "every active clause is a removable chip", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/requests?status=ok&backend[]=alpha&backend[]=gamma")

      assert sessions_shown(html) == ~w(cheap unknown)
      assert has_element?(view, "#filter-chip-status-ok", "Status: OK")
      assert has_element?(view, "#filter-chip-backend-alpha")
      assert has_element?(view, "#filter-chip-backend-gamma")

      view |> element("#filter-chip-backend-alpha-remove") |> render_click()
      path = assert_patch(view)
      assert path =~ "backend"
      refute path =~ "alpha"
      assert sessions_shown(render(view)) == ~w(unknown)
    end

    test "a dimension this page cannot apply is shown as ignored, and the table is whole", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, ~p"/requests?archetype=debug_loop&cost_min=abc")

      assert has_element?(view, "#filter-ignored-archetype", "ignored archetype=debug_loop")
      assert has_element?(view, "#filter-ignored-cost_min")
      assert sessions_shown(html) == ~w(cheap dear unknown)
    end

    test "the client-asserted user, key, class and session id are dimensions", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/requests?session_id=dear")
      assert sessions_shown(html) == ~w(dear)

      {:ok, view, html} = live(conn, ~p"/requests?user=nobody&class=main&key=no-such-key")
      assert sessions_shown(html) == []
      assert has_element?(view, "#filter-chip-user-nobody", "User (client-asserted): nobody")
      assert has_element?(view, "#filter-chip-class-main")
      assert has_element?(view, "#filter-chip-key-no-such-key")
      assert has_element?(view, "#filter-user")
    end
  end

  describe "clear" do
    test "is inert until something is filtered, then resets everything", %{conn: conn} do
      # Kept in the layout and hidden rather than removed, for the same
      # no-reflow reason as the cost bounds.
      {:ok, unfiltered, _html} = live(conn, ~p"/requests")
      assert has_element?(unfiltered, "#filter-clear[disabled]")

      {:ok, view, _html} = live(conn, ~p"/requests?cost=unpriced&backend_id[]=gamma")
      refute has_element?(view, "#filter-clear[disabled]")

      html = view |> element("#filter-clear") |> render_click()
      assert_patch(view, ~p"/requests")

      assert sessions_shown(html) == ~w(cheap dear unknown)
    end
  end
end
