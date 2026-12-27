defmodule IxwayWeb.RequestLive.LiveModeTest do
  # Not async: Live mode subscribes to the *global* digest topic, so any
  # concurrently-settling request from another module reaches this test's
  # view through the application's TailDigest and breaks its exact-count
  # assertions. It passed only because every module that drives the Writer
  # happens to be async: false today — a property of the rest of the suite,
  # not of this file.
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Gateway.InFlight
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.TailDigest

  # A full tail message as broadcast by Ixway.Observe.Writer.broadcast_tail/2.
  defp gateway_request(attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        requested_at: DateTime.utc_now(),
        requested_model: "claude-sonnet-4-5",
        resolved_model: "qwen3-32b",
        backend_id: "local-vllm",
        status: "ok",
        http_status: 200,
        stream: true,
        ttft_ms: 182,
        duration_ms: 2417,
        # The provider's raw meter (Anthropic-style: cached tokens excluded)
        # and Input, which includes the 300 read from cache.
        input_tokens: 1204,
        cache_read_tokens: 300,
        total_input_tokens: 1504,
        uncached_input_tokens: 1204,
        output_tokens: 356,
        cost_usd: "0.0042",
        unpriced: false,
        saving_usd: "0.0138",
        session_id: "sess_4f9c2b7a1d"
      },
      attrs
    )
  end

  # The page consumes coalesced digests, not raw events — built through
  # `TailDigest.digest/2` so these messages cannot drift from what the
  # server publishes.
  defp push_digest(view, events, dropped \\ 0) do
    send(view.pid, {:tail_digest, TailDigest.digest(events, dropped)})
    render(view)
  end

  defp push_request(view, row), do: push_digest(view, [{:row, row}])

  describe "authentication" do
    test "redirects unauthenticated visitors to the log-in page", %{conn: conn} do
      assert {:error, redirect} = live(conn, ~p"/requests?mode=live")
      assert {:redirect, %{to: path, flash: flash}} = redirect
      assert path == ~p"/users/log-in"
      assert %{"error" => "You must log in to access this page."} = flash
    end
  end

  describe "mode" do
    setup :register_and_log_in_user

    setup do
      Ixway.GlobalState.isolate()
    end

    test "History is the default and Live is a URL param, switched in place", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests")
      assert page_title(view) == "Requests · ixway"
      assert has_element?(view, "main h1", "Requests")
      assert has_element?(view, "#requests-mode-history.btn-primary[aria-current=true]")
      assert has_element?(view, "#request-filters")
      refute has_element?(view, "#live-table")

      view |> element("#requests-mode-live") |> render_click()
      assert_patch(view, ~p"/requests?mode=live")
      assert page_title(view) == "Requests · ixway"
      assert has_element?(view, "main h1", "Requests")
      assert has_element?(view, "main h1 + #requests-live-indicator")
      assert has_element?(view, "#requests-mode-live.btn-primary[aria-current=true]")
      assert has_element?(view, "#live-count", "0")
      refute has_element?(view, "#request-filters")

      view |> element("#requests-mode-history") |> render_click()
      assert_patch(view, ~p"/requests")
      assert page_title(view) == "Requests · ixway"
      assert has_element?(view, "main h1", "Requests")
      assert has_element?(view, "#request-filters")
      refute has_element?(view, "#requests-live-indicator")
      refute has_element?(view, "#live-count")
    end

    test "Live mode reads no ledger: a settled ledger row is not shown", %{conn: conn} do
      at = DateTime.utc_now()

      Ixway.Repo.insert!(%Ixway.Observe.RequestRecord{
        status: "ok",
        interrupted: false,
        requested_at: at,
        inserted_at: at,
        chain_id: "live-mode-#{System.unique_integer([:positive])}",
        chain_seq: 1,
        idempotency_key: :crypto.strong_rand_bytes(32),
        row_hash: :crypto.strong_rand_bytes(32),
        unpriced: true,
        requested_model: "ledger-only-model"
      })

      {:ok, history, _} = live(conn, ~p"/requests")
      assert render(history) =~ "ledger-only-model"

      {:ok, live_view, _} = live(conn, ~p"/requests?mode=live")
      refute render(live_view) =~ "ledger-only-model"
      assert has_element?(live_view, "#live-empty")
    end

    test "pause freezes the table, counts what it missed, and resume drops dead relays",
         %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/requests?mode=live")
      dying = entry()
      push_digest(view, [{:started, dying}])
      assert has_element?(view, "#requests-#{dying.request_id}")

      view |> element("#live-pause") |> render_click()
      assert has_element?(view, "#live-pause", "Resume")

      shown = gateway_request(%{})
      push_digest(view, [{:row, shown}], 2)
      refute has_element?(view, "#requests-#{shown.id}")
      assert has_element?(view, "#live-missed", "3")
      assert has_element?(view, "#live-count", "1")

      # The relay died while paused: its close was never seen, and it is not
      # in flight any more, so resuming removes it instead of leaving it spinning.
      view |> element("#live-pause") |> render_click()
      refute has_element?(view, "#requests-#{dying.request_id}")
      assert has_element?(view, "#live-pause", "Pause")

      after_resume = gateway_request(%{})
      push_request(view, after_resume)
      assert has_element?(view, "#requests-#{after_resume.id}")
    end
  end

  describe "live tail" do
    setup :register_and_log_in_user

    # Requests Live mode seeds its stream and its count from `InFlight.list/0`,
    # which is node-global ETS. Several modules call `InFlight.reset/0` on
    # entry and not on exit, so whatever they left in flight is still there
    # when this module runs — and then "the empty state" is a claim about the
    # previous module rather than about this view. It survived on module
    # ordering alone until new test files reshuffled the deck, at which point
    # it failed roughly one full-suite run in ten.
    # `Ixway.GlobalState` explains the two directions this can leak.
    setup do
      Ixway.GlobalState.isolate()
    end

    test "the empty state links the three steps to a first request", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      assert has_element?(
               view,
               ~s(#live-empty #live-get-started-backend[href="/configure/providers?new=provider&tab=cloud"])
             )

      assert has_element?(view, ~s(#live-empty #live-get-started-key[href="/me/keys/connect"]))

      assert has_element?(
               view,
               ~s(#live-empty #live-get-started-key-settings[href="/configure/access?tab=credentials"])
             )

      assert has_element?(
               view,
               ~s(#live-empty #live-get-started-harness[href="/me/keys/connect"])
             )

      assert has_element?(view, "#live-get-started-base-url-value", IxwayWeb.Endpoint.url())
    end

    # Gateway › Requests admits an operator without content, but Connect a
    # harness does not.
    test "a reader Connect refuses gets the steps without its buttons", %{conn: conn} do
      operator =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "operator",
          people_read: true,
          content_read: false
        })

      {:ok, view, _html} = live(log_in_user(conn, operator), ~p"/requests?mode=live")

      assert has_element?(view, "#live-get-started")
      refute has_element?(view, ~s(a[href="/me/keys/connect"]))
    end

    test "a configured gateway gets one line, not the guide", %{conn: conn} do
      Ixway.Gateway.Registry.put_backend(%Ixway.Gateway.Backend{
        id: "onboarding-probe",
        engine: :vllm,
        base_url: "http://127.0.0.1:9",
        resource_group: "onboarding-probe"
      })

      on_exit(fn -> Ixway.Gateway.Registry.delete_backend("onboarding-probe") end)

      {:ok, _key, _token} =
        Keys.create_key(%{
          name: "onboarding-probe-#{System.unique_integer([:positive])}"
        })

      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      assert has_element?(view, "#live-empty", "New requests appear here as they arrive.")
      refute has_element?(view, "#live-get-started")
    end

    test "renders a broadcast request as a stream row and increments the count", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      # The shared request rows: one column order with History, no Str column.
      assert has_element?(view, "#live-table th", "Time")
      refute has_element?(view, "#live-table th", "Str")
      assert has_element?(view, "#live-empty")
      assert has_element?(view, "#live-count", "0")

      row = gateway_request(%{})
      push_request(view, row)

      dom_id = "requests-#{row.id}"

      assert has_element?(view, "##{dom_id}")
      assert has_element?(view, "#live-count", "1")
      refute has_element?(view, "#live-empty")

      # requested_model -> resolved_model @ backend_id
      assert has_element?(view, "##{dom_id}", "claude-sonnet-4-5")
      assert has_element?(view, "##{dom_id}", "qwen3-32b")
      assert has_element?(view, "##{dom_id}", "local-vllm")

      # Status badge carries the status, the http status, and the ok color.
      assert has_element?(view, "##{dom_id}-status", "OK")
      assert has_element?(view, "##{dom_id}-status", "200")
      assert has_element?(view, ~s(##{dom_id}-status[class*="badge-success"]))

      # Stream indicator (the live-only mark, in the status cell), tokens and cost.
      assert has_element?(view, "##{dom_id}-stream-indicator")
      assert has_element?(view, "##{dom_id}-tokens", "356")
      # In is Input — total input — never the raw meter.
      assert has_element?(view, "##{dom_id}-tokens", "1,504")
      refute has_element?(view, "##{dom_id}-tokens", "1,204")
      # One request's cost and saving are unit money: four decimals
      # (`IxwayWeb.Metric.money/2` with `unit: true`).
      assert has_element?(view, "##{dom_id}-cost", "$0.0042")
      # The shared row has no "saved" line under cost.
      refute has_element?(view, "##{dom_id}-saving")
    end

    # The server paints UTC and the shared formatter paints the reader's zone; both
    # name their zone, so a time is never read without knowing which one.
    test "a row's time is the shared request time, with the canonical instant", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      row = gateway_request(%{})
      push_request(view, row)

      cell = "#requests-#{row.id}-time"

      assert has_element?(
               view,
               cell,
               Calendar.strftime(row.requested_at, "%b %-d, %H:%M") <> " UTC"
             )

      assert has_element?(view, ~s(#{cell} time[data-local-time="short"]))

      assert has_element?(
               view,
               ~s(#{cell} time[datetime="#{DateTime.to_iso8601(row.requested_at)}"])
             )

      assert has_element?(view, ~s(#{cell}[title$=" UTC"]))
    end

    test "columns follow the History order, time last", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")
      push_request(view, gateway_request(%{}))

      headers =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#live-table thead th")
        |> Enum.map(&String.trim(LazyHTML.text(&1)))

      assert headers == [
               "Model",
               "Status",
               "Session",
               "TTFT",
               "Duration",
               "Input → Output",
               "Cost",
               "Time",
               "Request details"
             ]
    end

    test "a settled row drills to its request, and its session chip to that key's ledger",
         %{conn: conn} do
      # At settlement nothing has derived the request into a conversation,
      # so the chip's honest landing is the ledger narrowed to the asserted
      # key — the same offer the request page makes for an underived row.
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      row = gateway_request(%{session_id: "sess_4f9c2b7a1d"})
      push_request(view, row)

      dom_id = "requests-#{row.id}"

      assert has_element?(view, ~s(##{dom_id}-session[title="sess_4f9c2b7a1d"]), "sess_4f9")
      refute has_element?(view, "##{dom_id}-session", "sess_4f9c2b7a1d")

      assert has_element?(
               view,
               ~s(##{dom_id}-session[href="/requests?session_id=sess_4f9c2b7a1d"])
             )

      assert has_element?(view, ~s(##{dom_id}-drill[href="/requests/#{row.id}?via=requests"]))

      # A row with no asserted key has no chip and no landing.
      anonymous = gateway_request(%{session_id: nil})
      push_request(view, anonymous)
      refute has_element?(view, "#requests-#{anonymous.id}-session")

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("##{dom_id}-session") |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-session_id-sess_4f9c2b7a1d")
    end

    test "unpriced rows show an UNPRICED badge and never $0", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      row = gateway_request(%{cost_usd: nil, unpriced: true, saving_usd: nil})
      html = push_request(view, row)

      dom_id = "requests-#{row.id}"

      assert has_element?(view, "##{dom_id}-unpriced", "UNPRICED")
      refute html =~ "$0"
    end

    test "color-codes error and cancelled statuses", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      error_row = gateway_request(%{status: "upstream_error", http_status: 502})
      cancelled_row = gateway_request(%{status: "client_cancelled", http_status: nil})
      push_request(view, error_row)
      push_request(view, cancelled_row)

      # Worded for a reader, never the stored token.
      assert has_element?(
               view,
               ~s(#requests-#{error_row.id}-status[class*="badge-error"]),
               "Backend error"
             )

      assert has_element?(
               view,
               ~s(#requests-#{cancelled_row.id}-status[class*="badge-warning"]),
               "Cancelled"
             )

      refute render(view) =~ "upstream_error"
      refute render(view) =~ "client_cancelled"
    end

    test "a key's rate refusal reads as a policy refusal, not a red fault", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      refused =
        gateway_request(%{
          status: "gateway_error",
          http_status: 429,
          resolved_model: nil,
          backend_id: nil,
          error: %{"type" => "rate_limit_error", "dimension" => "rpm", "key" => "laptop"}
        })

      failed = gateway_request(%{status: "gateway_error", http_status: 529, error: nil})
      push_request(view, refused)
      push_request(view, failed)

      status = ~s(#requests-#{refused.id}-status)
      assert has_element?(view, status <> ~s([class*="badge-warning"]), "Refused")
      assert has_element?(view, status, "429")
      assert has_element?(view, status, "RPM limit")
      refute has_element?(view, status <> ~s([class*="badge-error"]))
      assert has_element?(view, "#requests-#{refused.id}", "claude-sonnet-4-5")

      # A gateway error with no limit behind it is still a fault.
      assert has_element?(
               view,
               ~s(#requests-#{failed.id}-status[class*="badge-error"]),
               "Gateway error"
             )
    end

    test "inserts newest requests first", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      older = gateway_request(%{})
      newer = gateway_request(%{})
      push_request(view, older)
      html = push_request(view, newer)

      row_ids =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#live-rows > tr")
        |> LazyHTML.attribute("id")

      assert row_ids == ["requests-#{newer.id}", "requests-#{older.id}"]
      assert has_element?(view, "#live-count", "2")
    end
  end

  describe "in flight" do
    setup :register_and_log_in_user

    setup do
      Ixway.GlobalState.isolate()
    end

    defp entry(overrides \\ %{}) do
      Map.merge(
        %{
          request_id: Ecto.UUID.generate(),
          session_id: "cc-tail",
          requested_model: "claude-opus-5",
          resolved_model: "claude-opus-5",
          backend_id: "anthropic",
          stream: true,
          started_at: DateTime.utc_now()
        },
        overrides
      )
    end

    test "a page opened mid-request shows it rather than an empty table", %{conn: conn} do
      # Read from the lease table at mount, not only followed from broadcasts:
      # a long request that started before the page opened is exactly the one
      # worth seeing.
      request = entry()
      InFlight.checkout(request.backend_id, request)

      # The checkout announced itself on the raw topic, so the application's
      # TailDigest is holding a copy. Drain it while nobody is subscribed —
      # its timer must not re-deliver the entry into the mounted view below.
      TailDigest.flush()

      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      assert has_element?(view, "#requests-#{request.request_id}")
    end

    test "settling fills the row in rather than adding a second", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      request = entry()
      push_digest(view, [{:started, request}])
      assert has_element?(view, "#requests-#{request.request_id}-tokens .loading")

      push_digest(view, [{:row, gateway_request(%{id: request.request_id})}])

      assert has_element?(view, "#requests-#{request.request_id}")
      refute has_element?(view, "#requests-#{request.request_id}-tokens .loading")

      # Counted once, because it is one request rather than two events.
      assert has_element?(view, "#live-count", "1")
    end

    test "a relay that dies clears its row", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      request = entry()
      push_digest(view, [{:started, request}])
      assert has_element?(view, "#requests-#{request.request_id}")

      push_digest(view, [{:closed, request}])

      refute has_element?(view, "#requests-#{request.request_id}")
    end
  end

  # The lease closes when the relay returns, and the settled row is announced
  # after the writer stores it, so a digest flush can fall between the two.
  describe "one request, counted once" do
    setup :register_and_log_in_user

    setup do
      Ixway.GlobalState.isolate()
    end

    test "when its close reaches the page a digest before its settled row", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      request = entry()
      push_digest(view, [{:started, request}, {:closed, request}])
      assert has_element?(view, "#live-count", "1")

      push_digest(view, [{:row, gateway_request(%{id: request.request_id})}])

      assert has_element?(view, "#requests-#{request.request_id}")
      assert has_element?(view, "#live-count", "1")
    end

    test "when a fallback attempt opens a second lease for it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      request = entry()
      push_digest(view, [{:started, request}])
      push_digest(view, [{:closed, request}, {:started, %{request | backend_id: "fallback"}}])
      push_digest(view, [{:started, %{request | backend_id: "last-resort"}}])
      push_digest(view, [{:row, gateway_request(%{id: request.request_id})}])

      assert has_element?(view, "#live-count", "1")
    end

    test "when the page read it in flight before its start was delivered", %{conn: conn} do
      request = entry()
      InFlight.checkout(request.backend_id, request)
      TailDigest.flush()

      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")
      assert has_element?(view, "#live-count", "1")

      push_digest(view, [{:started, request}])

      assert has_element?(view, "#live-count", "1")
    end

    test "when many other relays end between its close and its settled row", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      # Enough closes to move its id into the older generation that Live keeps.
      requests = for _ <- 1..2_001, do: entry()
      push_digest(view, for(request <- requests, do: {:started, request}))
      push_digest(view, for(request <- requests, do: {:closed, request}))
      assert has_element?(view, "#live-count", "2001")

      settled = for request <- [hd(requests), List.last(requests)], do: request.request_id
      push_digest(view, for(id <- settled, do: {:row, gateway_request(%{id: id})}))

      assert has_element?(view, "#live-count", "2001")
    end

    test "when it closes while the page is paused and settles after", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      request = entry()
      push_digest(view, [{:started, request}])
      view |> element("#live-pause") |> render_click()
      push_digest(view, [{:closed, request}])
      view |> element("#live-pause") |> render_click()
      push_digest(view, [{:row, gateway_request(%{id: request.request_id})}])

      assert has_element?(view, "#requests-#{request.request_id}")
      assert has_element?(view, "#live-count", "1")
    end
  end

  describe "a whole digest" do
    setup :register_and_log_in_user

    test "applies in one message: starts, settlements, and closes together", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      dying = entry()
      push_digest(view, [{:started, dying}])

      starting = entry()
      settling = gateway_request(%{})

      # One message carries a 250ms interval's traffic: a new dispatch, an
      # unrelated settlement, and the death of the earlier relay.
      push_digest(view, [{:started, starting}, {:row, settling}, {:closed, dying}])

      assert has_element?(view, "#requests-#{starting.request_id}-tokens .loading")
      assert has_element?(view, "#requests-#{settling.id}")
      refute has_element?(view, "#requests-#{dying.request_id}")

      # Three requests seen (the dead relay was seen too) — one handle_info
      # that dropped events on the floor would count 1.
      assert has_element?(view, "#live-count", "3")
    end

    test "a settled row beats its own pending row whatever order they arrived in",
         %{conn: conn} do
      # Dispatch and settlement can land in the same interval, and PubSub
      # gives no cross-process ordering promise. The page applies starts
      # before rows precisely so the settled row always wins — even from this
      # worst-case arrival order.
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      request = entry()
      row = gateway_request(%{id: request.request_id})

      push_digest(view, [{:row, row}, {:started, request}])

      assert has_element?(view, "#requests-#{request.request_id}")

      refute has_element?(view, "#requests-#{request.request_id}-tokens .loading"),
             "the pending row overwrote the settled one"

      assert has_element?(view, "#live-count", "1")
    end

    test "elided events are disclosed, cumulatively", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?mode=live")

      refute has_element?(view, "#live-elided")

      push_digest(view, [{:row, gateway_request(%{})}], 3)
      assert has_element?(view, "#live-elided", "3")

      # The count accumulates across digests: the claim is "this tail is
      # missing this many events", not "the last interval dropped some".
      push_digest(view, [{:row, gateway_request(%{})}], 2)
      assert has_element?(view, "#live-elided", "5")
    end
  end
end
