defmodule IxwayWeb.RequestLiveUpdatesTest do
  @moduledoc """
  The requests page folding settled requests in as they arrive.

  Every test below asserts a *pair*: a matching row appears **and** a
  non-matching one does not. Asserting only the first would pass just as
  happily against a page that inserts everything, which is the failure this
  behaviour has to avoid — a filter that stops meaning anything the moment
  traffic arrives is worse than a page that never moves, because nothing on
  screen tells the reader which of the two they are looking at.

  The filter dimensions are exercised against directly sent digest messages —
  the page's real input since the raw firehose was coalesced behind
  `Ixway.Observe.TailDigest` — so each case is one row and one rule. `arrival`
  carries the one end-to-end case that pins the payload *contract*: a real
  settlement through `Ixway.Observe.emit/1` has to travel writer → digest →
  page, so neither the writer's shape nor the digest's wiring can drift away
  from what the page folds.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, TailDigest}

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  # The writer's broadcast payload (`Ixway.Observe.Writer.broadcast_tail/2`),
  # with the fields each test cares about overridden. `cost_usd` is a *string*
  # on the wire while the filter bounds are Decimals — the conversion the page
  # has to get right, so the fixture keeps the string.
  defp payload(overrides) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        requested_at: DateTime.utc_now(),
        inserted_at: DateTime.utc_now(),
        requested_model: "some-model",
        resolved_model: "some-model",
        backend_id: "alpha",
        status: "ok",
        http_status: 200,
        stream: false,
        ttft_ms: 12,
        duration_ms: 34,
        input_tokens: 10,
        output_tokens: 2,
        cache_read_tokens: nil,
        cost_usd: "0.5",
        unpriced: false,
        saving_usd: nil,
        baseline_unpriced: false,
        interrupted: false,
        session_id: "live-session"
      },
      Map.new(overrides)
    )
  end

  # No sleeping. The digest message is sent straight to the view — shaped by
  # `TailDigest.digest/2` so it cannot drift from what the server publishes —
  # and `:sys.get_state/1` then blocks until everything ahead of it, ours
  # included, has been handled.
  defp settle(view, overrides \\ []) do
    row = payload(overrides)
    send(view.pid, {:tail_digest, TailDigest.digest([{:row, row}])})
    _state = :sys.get_state(view.pid)
    row
  end

  defp shown?(view, row), do: has_element?(view, "#requests-#{row.id}")

  # `LazyHTML.query/2` rather than `filter/2`: `filter/2` narrows the root
  # nodes it is given, so on a whole rendered page it matches nothing at all
  # and would report every table as empty.
  defp row_count(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#requests-rows tr")
    |> Enum.count()
  end

  describe "arrival" do
    test "a settled request appears without a reload", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests")
      assert has_element?(view, "#requests-empty")

      row = settle(view)

      assert shown?(view, row)
      refute has_element?(view, "#requests-empty")
    end

    test "a real settlement through the writer lands on the page", %{conn: conn} do
      # The contract test. Everything else here sends a hand-built digest;
      # if the writer's broadcast shape or the digest's subscription wiring
      # changed underneath us, only this one would notice. The explicit
      # `flush` stands in for the coalescing timer — waiting it out would be
      # asserting on the clock.
      {:ok, view, _html} = live(conn, ~p"/requests")
      refute has_element?(view, "#requests-rows tr")

      emit("end-to-end")
      Observe.sync()
      TailDigest.flush()
      _state = :sys.get_state(view.pid)

      assert has_element?(view, "#requests-rows tr")
    end

    # The broadcast keeps the provider's raw meter as `input_tokens` (the
    # overview fold sums it against the hour rollups) and states Input beside
    # it, so a live row shows the figure its reconciling query will.
    test "a live row's In is total input, not the provider's raw meter", %{conn: conn} do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Observe.tail_topic())
      {:ok, view, _html} = live(conn, ~p"/requests")

      Observe.emit(%Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: DateTime.utc_now(),
        completed_at: DateTime.utc_now(),
        status: :ok,
        http_status: 200,
        stream: false,
        session: %{id: "cached-live", agent_id: nil, parent: nil, source: "client_header"},
        request_body: ~s({"model":"some-model","messages":[]}),
        response_body:
          ~s({"usage":{"input_tokens":10,"output_tokens":2,"cache_read_input_tokens":5000,"cache_creation_input_tokens":1000}}),
        requested_model: "some-model",
        resolved_model: "some-model",
        backend_id: "alpha",
        egress_path: :passthrough
      })

      Observe.sync()

      assert_receive {:gateway_request,
                      %{
                        id: id,
                        input_tokens: 10,
                        total_input_tokens: 6_010,
                        uncached_input_tokens: 10
                      }}

      TailDigest.flush()
      _state = :sys.get_state(view.pid)

      assert has_element?(view, "#requests-#{id} td:nth-child(6)", "6,010")
      refute has_element?(view, "#requests-#{id} td:nth-child(6)", ~r/^\s*10\s*→/)
    end

    test "the same request arriving twice does not double the table", %{conn: conn} do
      # The mount query and the subscription overlap: a row read from Postgres
      # can arrive in a digest a moment later. Sharing the dom id is what
      # makes that race a move rather than a duplicate.
      {:ok, view, _html} = live(conn, ~p"/requests")

      row = settle(view)
      assert row_count(view) == 1

      send(view.pid, {:tail_digest, TailDigest.digest([{:row, row}])})
      _state = :sys.get_state(view.pid)

      assert row_count(view) == 1
    end
  end

  describe "the status filter" do
    test "admits its status and refuses the others", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?status=ok")

      matching = settle(view, status: "ok")
      other = settle(view, status: "upstream_error")

      assert shown?(view, matching)
      refute shown?(view, other)
    end

    test "no status selected admits every status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests")

      errored = settle(view, status: "gateway_error")

      assert shown?(view, errored)
    end
  end

  # The broadcast has no outcome column: the page derives it from the status
  # and error the broadcast does carry, so a refusal and a gateway fault —
  # both `gateway_error` — fold into different filters.
  describe "the outcome filter" do
    test "refused admits a refusal and refuses a gateway fault with the same status", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/requests?outcome=refused")

      refused =
        settle(view,
          status: "gateway_error",
          http_status: 429,
          error: %{"type" => "rate_limit_error", "dimension" => "rpm"}
        )

      fault =
        settle(view,
          status: "gateway_error",
          http_status: 529,
          error: %{"message" => "no backend could take it"}
        )

      ok = settle(view, status: "ok")

      assert shown?(view, refused)
      refute shown?(view, fault)
      refute shown?(view, ok)
      # Badged as the refusal it is on arrival, not as a fault until a reload.
      assert has_element?(view, "#requests-#{refused.id} .badge-warning", "Refused")
      refute has_element?(view, "#requests-#{refused.id} .badge-error")
    end

    test "failed and cancelled admit what the tile calls not ok, and nothing refused", %{
      conn: conn
    } do
      {:ok, view, _html} =
        live(conn, ~p"/requests?outcome[]=failed&outcome[]=cancelled")

      fault = settle(view, status: "gateway_error", http_status: 500, error: nil)
      upstream = settle(view, status: "upstream_error", http_status: 502)
      cancelled = settle(view, status: "client_cancelled")

      refused =
        settle(view,
          status: "gateway_error",
          http_status: 403,
          error: %{"type" => "permission_error", "dimension" => "budget"}
        )

      assert shown?(view, fault)
      assert shown?(view, upstream)
      assert shown?(view, cancelled)
      refute shown?(view, refused)
    end
  end

  describe "the backend multi-select" do
    test "admits the selected backends and refuses the rest", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?backend_id[]=alpha&backend_id[]=beta")

      alpha = settle(view, backend_id: "alpha")
      beta = settle(view, backend_id: "beta")
      gamma = settle(view, backend_id: "gamma")

      assert shown?(view, alpha)
      assert shown?(view, beta)
      refute shown?(view, gamma)
    end

    test "an empty selection is no constraint, not no matches", %{conn: conn} do
      # The asymmetry that makes this worth its own test: `[]` reads naturally
      # as "nothing selected, match nothing", and the query says the opposite.
      {:ok, view, _html} = live(conn, ~p"/requests")

      row = settle(view, backend_id: "some-backend-nobody-picked")

      assert shown?(view, row)
    end

    test "a backend first seen live becomes selectable", %{conn: conn} do
      # The chip list comes from the registry's declared topology at mount, so
      # without this the filter cannot express a backend that only just
      # started serving traffic — one added to config after boot, say.
      {:ok, view, _html} = live(conn, ~p"/requests")
      refute has_element?(view, "select[name='backend[]'] option[value='delta']")

      settle(view, backend_id: "delta")

      assert has_element?(view, "select[name='backend[]'] option[value='delta']")
    end
  end

  describe "the cost filter" do
    test "unpriced admits unpriced rows and refuses priced ones", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?cost=unpriced")

      unpriced = settle(view, cost_usd: nil, unpriced: true)
      priced = settle(view, cost_usd: "0.5", unpriced: false)

      assert shown?(view, unpriced)
      refute shown?(view, priced)
    end

    test "a priced range with a zero minimum still refuses unpriced rows", %{conn: conn} do
      # The same rule in live form. An unknown cost does not satisfy "costs at
      # least nothing"; treating it as $0 is exactly the state the ledger
      # refuses to collapse, and it must not be reintroduced on the arrival
      # path.
      {:ok, view, _html} = live(conn, ~p"/requests?cost=priced&cost_min=0")

      priced = settle(view, cost_usd: "0.5", unpriced: false)
      unpriced = settle(view, cost_usd: nil, unpriced: true)

      assert shown?(view, priced)
      refute shown?(view, unpriced)
    end

    test "the priced range narrows before a bound is typed", %{conn: conn} do
      # Selecting the range means priced rows immediately. Waiting for a bound
      # would let unpriced rows in and then evict them mid-typing.
      {:ok, view, _html} = live(conn, ~p"/requests?cost=priced")

      priced = settle(view, cost_usd: "0.5", unpriced: false)
      unpriced = settle(view, cost_usd: nil, unpriced: true)

      assert shown?(view, priced)
      refute shown?(view, unpriced)
    end

    test "a minimum refuses cheaper rows", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?cost=priced&cost_min=1")

      dear = settle(view, cost_usd: "2.5")
      cheap = settle(view, cost_usd: "0.5")

      assert shown?(view, dear)
      refute shown?(view, cheap)
    end

    test "a maximum refuses dearer rows", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?cost=priced&cost_max=1")

      cheap = settle(view, cost_usd: "0.5")
      dear = settle(view, cost_usd: "2.5")

      assert shown?(view, cheap)
      refute shown?(view, dear)
    end

    test "a half-typed bound does not start refusing rows", %{conn: conn} do
      # `phx-change` fires per keystroke, so an unparseable bound has to mean
      # "not a bound yet" on the arrival path too — otherwise typing a number
      # freezes the page for as long as the value is incomplete.
      {:ok, view, _html} = live(conn, ~p"/requests?cost=priced&cost_min=.")

      priced = settle(view, cost_usd: "0.5")
      unpriced = settle(view, cost_usd: nil, unpriced: true)

      assert shown?(view, priced)
      refute shown?(view, unpriced)
    end

    test "no cost filter admits both priced and unpriced rows", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests")

      priced = settle(view, cost_usd: "0.5")
      unpriced = settle(view, cost_usd: nil, unpriced: true)

      assert shown?(view, priced)
      assert shown?(view, unpriced)
    end
  end

  describe "the session filter" do
    test "admits its session and refuses the others", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?session_id=watched")

      mine = settle(view, session_id: "watched")
      theirs = settle(view, session_id: "someone-else")

      assert shown?(view, mine)
      refute shown?(view, theirs)
    end

    test "the empty state gives way to the first matching arrival", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?session_id=watched")
      assert has_element?(view, "#requests-empty")

      ignored = settle(view, session_id: "someone-else")

      # A non-matching arrival must not clear the empty state either — the
      # table would then claim to hold rows it is not showing.
      assert has_element?(view, "#requests-empty")
      refute shown?(view, ignored)

      matching = settle(view, session_id: "watched")

      refute has_element?(view, "#requests-empty")
      assert shown?(view, matching)
    end
  end

  defp emit(session) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session, agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"some-model","messages":[]}),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":2}}),
      requested_model: "some-model",
      resolved_model: "some-model",
      backend_id: "alpha",
      egress_path: :passthrough
    })
  end

  describe "in flight" do
    setup do
      Ixway.GlobalState.isolate()
      :ok
    end

    defp row_count(view, selector) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.count()
    end

    defp start_request(view, overrides \\ %{}) do
      entry =
        Map.merge(
          %{
            request_id: Ecto.UUID.generate(),
            session_id: "cc-live",
            requested_model: "claude-opus-5",
            resolved_model: "claude-opus-5",
            backend_id: "anthropic",
            stream: true,
            started_at: DateTime.utc_now()
          },
          overrides
        )

      send(view.pid, {:tail_digest, TailDigest.digest([{:started, entry}])})
      _ = :sys.get_state(view.pid)
      entry
    end

    defp close(view, entry) do
      send(view.pid, {:tail_digest, TailDigest.digest([{:closed, entry}])})
      _ = :sys.get_state(view.pid)
    end

    test "a request appears while it is still running", %{conn: conn} do
      # It used to appear only once it settled, so a conversation showed
      # nothing at all for the whole time the model was thinking.
      {:ok, view, _html} = live(conn, ~p"/requests")

      assert has_element?(view, "#requests-empty")

      entry = start_request(view)

      refute has_element?(view, "#requests-empty")
      assert has_element?(view, "#requests-#{entry.request_id}")

      # And it says the numbers are coming rather than reporting them as
      # missing (an em dash) or as zero, which are different facts.
      assert has_element?(view, "#requests-#{entry.request_id} .loading")
      refute has_element?(view, ~s(#requests-#{entry.request_id} a[href^="/requests/"]))
    end

    test "settling replaces the pending row rather than adding one", %{conn: conn} do
      # The id is minted at dispatch precisely so these are one row. If they
      # were two the table would double every request.
      {:ok, view, _html} = live(conn, ~p"/requests")

      entry = start_request(view)
      assert row_count(view, "#requests-rows tr") == 1

      settle(view, %{id: entry.request_id, session_id: entry.session_id, output_tokens: 42})

      assert row_count(view, "#requests-rows tr") == 1
      assert has_element?(view, "#requests-#{entry.request_id}")
      refute has_element?(view, "#requests-#{entry.request_id} .loading")
    end

    test "a relay that dies clears its row instead of leaving it spinning",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests")

      entry = start_request(view)
      assert has_element?(view, "#requests-#{entry.request_id}")

      close(view, entry)

      refute has_element?(view, "#requests-#{entry.request_id}")
    end

    test "a close after settlement does not delete the settled row", %{conn: conn} do
      # The lease releases around the same time the envelope is emitted, and
      # the order is not guaranteed. Deleting by id on every close would take
      # the real row with it.
      {:ok, view, _html} = live(conn, ~p"/requests")

      entry = start_request(view)
      settle(view, %{id: entry.request_id, session_id: entry.session_id})

      close(view, entry)

      assert has_element?(view, "#requests-#{entry.request_id}"),
             "a late close deleted the settled row"
    end

    test "a filter it cannot answer keeps it out rather than guessing", %{conn: conn} do
      # A running request has no status, no tokens and no cost. Showing it
      # under a status filter would make the filter quietly stop narrowing,
      # which is the failure `matches?/2` exists to prevent for settled rows.
      {:ok, view, _html} = live(conn, ~p"/requests?status=ok")

      entry = start_request(view)

      refute has_element?(view, "#requests-#{entry.request_id}")

      # A filter it *can* answer still applies.
      {:ok, backend, _html} = live(conn, ~p"/requests?#{[backend_id: ["ollama"]]}")

      other = start_request(backend, %{backend_id: "anthropic"})
      refute has_element?(backend, "#requests-#{other.request_id}")

      mine = start_request(backend, %{backend_id: "ollama"})
      assert has_element?(backend, "#requests-#{mine.request_id}")
    end
  end
end
