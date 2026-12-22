defmodule IxwayWeb.DashboardTest do
  @moduledoc """
  Exercise the dashboard shell and what it shows after traffic settles.
  The route authorization matrix exercises anonymous deep links.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Ledger, Overview}
  alias Ixway.Repo

  describe "signed in" do
    setup :register_and_log_in_user

    test "the shell renders one navigation, with the current page marked", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      # The sidebar replaced a stock navbar that linked to phoenixframework.org
      # and a second, stacked auth menu in the root layout.
      assert has_element?(view, "nav a[href='/requests']")
      assert has_element?(view, "#nav-sidebar a[href='/configure/providers'].menu-active")
      assert has_element?(view, "#settings-tab-backends[href='/fleet'][aria-current=page]")
      refute has_element?(view, "nav a[href='/tail']")
      assert has_element?(view, "header a[href='/docs']")
      refute has_element?(view, "#user-menu a[href='/api-docs']")
      refute has_element?(view, "a[href='https://phoenixframework.org/']")
    end

    test "inference debt is a built operational surface", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/inference-debt")

      assert html =~ "Candidates: requests repeated across sessions"
      assert has_element?(view, "#filter-window-month[checked]")
      # The Money pages' shared set: 7d, 30d and a month field; nothing wider.
      assert has_element?(view, "#filter-window-week")
      refute has_element?(view, "#filter-window-quarter")
      refute has_element?(view, "#filter-window-year")
    end
  end

  describe "with settled traffic" do
    setup :register_and_log_in_user

    setup do
      on_exit(&Observe.sync/0)
      :ok
    end

    test "the overview counts requests and the requests page lists them", %{conn: conn} do
      # Inside the overview's window: the fixture timestamp the other tests use
      # is two days old, and the overview summarises a recent window.
      emit(session_id: "dash-session", output_tokens: 42, requested_at: DateTime.utc_now())
      Observe.sync()

      # `Ixway.Observe.Overview` is a named singleton whose folded state
      # outlives the SQL sandbox rollback, so it carries counts from whatever
      # ran before. Reconciling pins it to *this* test's database.
      :ok = Overview.reconcile()

      # The count, not the label. `assert overview =~ "Requests"` matched a
      # static <.stat label=...> that renders whether or not a single request
      # was ever settled, so the emit above was decorative.
      {:ok, view, _html} = live(conn, ~p"/organization")
      assert has_element?(view, "p.page-scope", "1 request")

      {:ok, requests, _html} = live(conn, ~p"/requests")
      # The table element is always in the DOM — it only gains a `hidden`
      # class when empty — so its presence proved nothing about settlement.
      assert has_element?(requests, "#requests-table tbody tr")
      assert has_element?(requests, "td", "dashboard-model")
    end

    test "an unpriced request never renders a dollar amount", %{conn: conn} do
      # No price rows exist for this model in the test database, so the ledger
      # settles it UNPRICED — the passing state (unknown is not zero), not a defect.
      emit(session_id: "unpriced-session", model: "no-such-model-anywhere")
      Observe.sync()

      {:ok, view, _html} = live(conn, ~p"/requests?#{[session_id: "unpriced-session"]}")

      assert has_element?(view, "#requests-table")
      assert render(view) =~ "UNPRICED"
      refute render(view) =~ "$0.00"
    end

    test "the inspector shows a request and replays its captured response", %{conn: conn} do
      emit(session_id: "inspect-session")
      Observe.sync()

      request = Ledger.recent(session_id: "inspect-session", limit: 1) |> hd()

      {:ok, view, _html} = live(conn, ~p"/requests/#{request.id}")

      assert has_element?(view, "#panel-overview")
      assert render(view) =~ "dashboard-model"

      # The Response tab is fed by Observe.Replay over the captured bytes —
      # the ledger row alone cannot say what the model actually returned.
      view |> element("#tab-response") |> render_click()

      # The panel renders on any tab flip; what proves the replay ran is the
      # decoded *content*. With capture dropped or the decoder broken this
      # panel says "Nothing to replay" and the old assertion still passed.
      response = render(view)
      assert response =~ "hello"
      refute response =~ "Nothing to replay"
    end

    test "sessions groups the ledger and links back to its requests", %{conn: conn} do
      emit(session_id: "grouped-session")
      emit(session_id: "grouped-session", requested_at: recent(30))
      Observe.sync()

      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, "#sessions-table")
      # `or has_element?(view, "[title]")` made this a no-op: unpriced money
      # cells carry a title attribute, so the right branch was always true.
      assert has_element?(view, "#sessions-table tbody tr")
      assert has_element?(view, "a[href='/requests?session_id=grouped-session']")
    end
  end

  describe "routing" do
    setup :register_and_log_in_user
    setup :seed_legacy_routing_row

    test "renders rows whose outcomes predate structured serialization", %{conn: conn} do
      # `routing_decision` is written once at settlement and never rewritten,
      # so rows recorded before outcomes became maps keep their inspect/1
      # strings forever. Indexing a binary with Access raises, which took the
      # whole page down — and no test caught it, because tests only ever
      # create rows in the current format.
      {:ok, view, _html} = live(conn, ~p"/routing")

      # The replay-fidelity prose is static, so it lives in the heading's (i)
      # and no longer as a banner (routing_live_test refutes the banner id).
      assert has_element?(view, ".ix-info-pop", "live gateway memory")
      assert render(view) =~ "legacy"
    end
  end

  defp seed_legacy_routing_row(_context) do
    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.bingenerate(),
        session_id: "legacy-routing",
        requested_model: "old-model",
        resolved_model: "old-model",
        status: "ok",
        http_status: 200,
        requested_at: DateTime.utc_now(),
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "legacy-routing"),
        chain_id: "legacy-test",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "legacy-routing-row"),
        hash_version: 1,
        inserted_at: DateTime.utc_now(),
        routing_decision: %{
          "requested_model" => "old-model",
          "resolved_via" => "explicit",
          "candidates" => [
            %{"backend" => "b", "model" => "old-model"},
            %{"backend" => "c", "model" => "old-model"}
          ],
          "excluded" => [],
          "attempts" => [
            %{
              "target" => %{"backend" => "b", "model" => "old-model"},
              "outcome" => "{:diverted, 1, 1}"
            },
            %{"target" => %{"backend" => "c", "model" => "old-model"}, "outcome" => ":relayed"}
          ],
          "policy_id" => "default",
          "policy_source" => "oss_default"
        }
      }
    ])

    :ok
  end

  # Recent rather than fixed: `Sessions.overview/1` bounds its aggregate to
  # the last seven days, and a pinned date aged out of that window and broke
  # the sessions test below a week after it was written.
  defp recent(offset_seconds \\ 0) do
    DateTime.utc_now()
    |> DateTime.add(-1, :hour)
    |> DateTime.add(offset_seconds, :second)
  end

  defp emit(overrides) do
    session_id = Keyword.fetch!(overrides, :session_id)
    model = Keyword.get(overrides, :model, "dashboard-model")
    output = Keyword.get(overrides, :output_tokens, 5)
    requested_at = Keyword.get(overrides, :requested_at, recent())

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested_at,
      completed_at: DateTime.add(requested_at, 1, :second),
      first_byte_at: DateTime.add(requested_at, 500, :millisecond),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      # Capped, so it classifies as a conversation turn: a bare body is a
      # probe, and the session index's default hides a session of probes alone.
      request_body: ~s({"model":"#{model}","max_tokens":4096,"messages":[]}),
      response_body:
        ~s({"id":"msg_1","model":"#{model}","role":"assistant","stop_reason":"end_turn",) <>
          ~s("content":[{"type":"text","text":"hello"}],) <>
          ~s("usage":{"input_tokens":10,"output_tokens":#{output}}}),
      requested_model: model,
      resolved_model: model,
      backend_id: "dashboard-backend",
      egress_path: :passthrough
    })
  end
end
