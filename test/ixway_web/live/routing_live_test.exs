defmodule IxwayWeb.RoutingLiveTest do
  @moduledoc """
  The routing page against a moving ledger.

  It loaded once at mount, so a decision recorded while someone was reading it
  never appeared — which is the failure mode that matters here, because the
  page exists to be watched during exactly the traffic that produces new
  decisions.

  It is also the one dashboard whose content is *not* in the tail broadcast:
  the payload settles a request, the page renders its `routing_decision`. So
  the tail can only be a hint to re-read, and these tests pin both halves of
  that — that the hint arrives over PubSub, and that a burst of hints costs one
  query rather than one per request.
  """

  # Not async: subscribes to the global ingest topic, and drives it.
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.Drill

  setup :register_and_log_in_user

  @interesting %{
    "requested_model" => "router-model",
    "resolved_via" => "alias",
    "candidates" => [
      %{"backend" => "primary", "model" => "router-model"},
      %{"backend" => "spare", "model" => "router-model"}
    ],
    "excluded" => [],
    "attempts" => [
      %{
        "target" => %{"backend" => "primary", "model" => "router-model"},
        "outcome" => %{"kind" => "diverted", "inflight" => 4, "limit" => 4}
      },
      %{
        "target" => %{"backend" => "spare", "model" => "router-model"},
        "outcome" => %{"kind" => "relayed"}
      }
    ],
    "candidate_states" => [],
    "policy_id" => "default",
    "policy_source" => "oss_default"
  }

  @boring %{
    "requested_model" => "router-model",
    "resolved_via" => "explicit",
    "candidates" => [%{"backend" => "primary", "model" => "router-model"}],
    "excluded" => [],
    "attempts" => [
      %{
        "target" => %{"backend" => "primary", "model" => "router-model"},
        "outcome" => %{"kind" => "relayed"}
      }
    ],
    "candidate_states" => [],
    "policy_id" => "default",
    "policy_source" => "oss_default"
  }

  # A routing row straight into the ledger. The decision is what this page
  # renders and it is written once at settlement, so seeding it directly is
  # both faithful and the only way to control the shape under test.
  defp seed_routing_row(decision) do
    id = Ecto.UUID.generate()
    seq = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        session_id: "routing-#{seq}",
        requested_model: "router-model",
        resolved_model: "router-model",
        status: "ok",
        http_status: 200,
        requested_at: DateTime.utc_now(),
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "routing-key-#{seq}"),
        chain_id: "routing-test-#{seq}",
        chain_seq: seq,
        row_hash: :crypto.hash(:sha256, "routing-row-#{seq}"),
        hash_version: 1,
        inserted_at: DateTime.utc_now(),
        routing_decision: decision
      }
    ])

    id
  end

  # Only the fields this page's refresh path reads; it re-queries rather than
  # folding, so the payload is a signal and nothing more.
  defp tail_row(id) do
    %{
      id: id,
      requested_at: DateTime.utc_now(),
      inserted_at: DateTime.utc_now(),
      requested_model: "router-model",
      resolved_model: "router-model",
      backend_id: "spare",
      status: "ok",
      http_status: 200,
      stream: false,
      ttft_ms: 10,
      duration_ms: 20,
      input_tokens: 1,
      output_tokens: 1,
      cache_read_tokens: nil,
      cost_usd: nil,
      unpriced: true,
      saving_usd: nil,
      baseline_unpriced: true,
      interrupted: false,
      session_id: "routing-live"
    }
  end

  defp announce_settled(id) do
    Phoenix.PubSub.broadcast(
      Ixway.PubSub,
      Ixway.Observe.tail_topic(),
      {:gateway_request, tail_row(id)}
    )
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  describe "the filter is the URL" do
    test "an outcome narrows to decisions with an attempt that ended that way", %{conn: conn} do
      diverted = seed_routing_row(@interesting)
      relayed = seed_routing_row(@boring)

      {:ok, view, _html} = live(conn, ~p"/routing?outcome=diverted")
      view |> element("#interesting-toggle") |> render_click()

      assert has_element?(view, "#filter-chip-outcome-diverted", "Outcome: Diverted")
      assert has_element?(view, "#routing-#{diverted}")
      refute has_element?(view, "#routing-#{relayed}")

      # Every decision relayed something, so `relayed` is both; the
      # negation of `diverted` is the boring one alone.
      {:ok, both, _html} = live(conn, ~p"/routing?outcome=relayed")
      both |> element("#interesting-toggle") |> render_click()
      assert has_element?(both, "#routing-#{diverted}")
      assert has_element?(both, "#routing-#{relayed}")

      {:ok, negated, _html} = live(conn, ~p"/routing?not[outcome]=diverted")
      negated |> element("#interesting-toggle") |> render_click()
      refute has_element?(negated, "#routing-#{diverted}")
      assert has_element?(negated, "#routing-#{relayed}")
    end

    test "the chip's ✕ patches the URL without it, and a settlement keeps the narrowing", %{
      conn: conn
    } do
      diverted = seed_routing_row(@interesting)

      {:ok, view, _html} = live(conn, ~p"/routing?outcome=incapable")
      refute has_element?(view, "#routing-#{diverted}")

      # A settlement re-queries with the filter still in assigns.
      announce_settled(diverted)
      send(view.pid, :refresh)
      _ = :sys.get_state(view.pid)
      refute has_element?(view, "#routing-#{diverted}")

      view |> element("#filter-chip-outcome-incapable-remove") |> render_click()
      assert_patch(view, "/routing")
      assert has_element?(view, "#routing-#{diverted}")
    end

    test "a dimension the page cannot apply is an ignored chip, never a silent slice", %{
      conn: conn
    } do
      diverted = seed_routing_row(@interesting)

      {:ok, view, _html} = live(conn, ~p"/routing?colour=red&status=ok")

      assert has_element?(view, "#filter-ignored-colour", "ignored colour=red")
      assert has_element?(view, "#filter-ignored-status")
      assert has_element?(view, "#routing-#{diverted}")
    end

    test "a drill lands with its window and its way back", %{conn: conn} do
      diverted = seed_routing_row(@interesting)

      filter =
        Filter.put(Filter.new(:requests), {:model, :eq, "router-model"})

      href = Drill.to({:routing, filter}, %{window: :day, via: :requests})
      {:ok, view, _html} = live(conn, href)

      assert has_element?(view, "#filter-chip-model-router-model")
      assert has_element?(view, "#filter-window-day[checked]")
      assert has_element?(view, ~s(#scope-via[href="/requests?window=day"]), "Requests")
      assert has_element?(view, "#routing-#{diverted}")
    end
  end

  describe "reading a decision" do
    @enforced Map.merge(@interesting, %{
                "resolved_via" => "intent",
                "intent" => "ixway/auto",
                "reason" => "strategy",
                "candidate_states" => [
                  %{"backend" => "primary", "model" => "router-model"},
                  %{"backend" => "spare", "model" => "router-model"}
                ],
                "selected" => %{"backend" => "spare", "model" => "router-model"},
                "strategy" => %{
                  "module" => "Ixway.Gateway.Routing.Capability",
                  "mode" => "enforce",
                  "replay" => %{"fallback" => nil},
                  "ranked" => [
                    %{"backend" => "spare", "model" => "router-model"},
                    %{"backend" => "primary", "model" => "router-model"}
                  ],
                  "agrees" => true
                },
                "excluded" => [
                  %{
                    "target" => %{"backend" => "slow", "model" => "router-model"},
                    "reason" => "cooldown"
                  }
                ]
              })

    test "the heading carries a scope line and Ask, and the evidence folds away", %{conn: conn} do
      id = seed_routing_row(@enforced)

      {:ok, view, _html} = live(conn, ~p"/routing")

      assert has_element?(view, "[data-page-ask-context]")
      assert has_element?(view, "p.page-scope", "1 decision")
      refute has_element?(view, "#replay-fidelity-notice")
      # Candidates sit in a collapsed disclosure, counted, not in the row.
      assert has_element?(view, "#routing-#{id}-evidence:not([open]) summary", "Candidates")
    end

    test "each decision leads with an outcome word and a short headline", %{conn: conn} do
      id = seed_routing_row(@enforced)

      {:ok, view, _html} = live(conn, ~p"/routing")

      assert has_element?(view, "#routing-#{id}-verdict", "Decided")
      assert has_element?(view, "#routing-#{id}-verdict", "Chose spare/router-model")
      refute has_element?(view, "#routing-#{id}-verdict", "over the declared order")

      # The full sentence and the mechanism live behind "Why", as facts.
      assert has_element?(view, "#routing-#{id}-why:not([open]) summary", "Why")

      assert has_element?(
               view,
               "#routing-#{id}-why dl dd",
               "Strategy Capability chose spare/router-model over the declared order"
             )

      assert has_element?(view, "#routing-#{id}-why dt", "Routing profile")
      assert has_element?(view, "#routing-#{id}-why dd", "Routing profile named by the client")

      assert has_element?(
               view,
               "#routing-#{id}-why dd",
               "at its declared concurrency limit (4/4)"
             )

      refute render(view) =~ "%{"
    end

    test "attempts read as an ordered sequence with outcome words", %{conn: conn} do
      id = seed_routing_row(@enforced)

      {:ok, view, _html} = live(conn, ~p"/routing")

      assert has_element?(view, "#routing-#{id}-attempts li", "primary/router-model")
      assert has_element?(view, "#routing-#{id}-attempts li", "Diverted")
      assert has_element?(view, "#routing-#{id}-attempts li", "Relayed")

      html = view |> element("#routing-#{id}-attempts") |> render()
      assert html =~ ~r/primary\/router-model.*Diverted.*spare\/router-model.*Relayed/s
    end

    test "exclusions fold into a counted table of target and reason", %{conn: conn} do
      id = seed_routing_row(@enforced)

      {:ok, view, _html} = live(conn, ~p"/routing")

      assert has_element?(view, "#routing-#{id}-excluded:not([open]) summary", "Excluded")
      assert has_element?(view, "#routing-#{id}-excluded summary", "1")
      assert has_element?(view, "#routing-#{id}-exclusions td", "slow/router-model")
      assert has_element?(view, "#routing-#{id}-exclusions td", "cooling down after failures")
    end

    test "the summary counts outcomes and narrows the list", %{conn: conn} do
      decided = seed_routing_row(@enforced)
      declared = seed_routing_row(@interesting)

      {:ok, view, _html} = live(conn, ~p"/routing")

      assert has_element?(view, "#routing-summary-decided", "Decided")
      assert has_element?(view, "#routing-summary-decided", "1")
      assert has_element?(view, "#routing-summary-declared", "1")
      assert has_element?(view, "#routing-summary-exclusions", "cooling down after failures")

      view |> element("#routing-summary-decided") |> render_click()

      assert has_element?(view, "#routing-#{decided}")
      refute has_element?(view, "#routing-#{declared}")

      # The same word again widens it.
      view |> element("#routing-summary-decided") |> render_click()
      assert has_element?(view, "#routing-#{declared}")
    end

    test "a routing profile narrows the page to the decisions it made", %{conn: conn} do
      mine = seed_routing_row(@enforced)
      other = seed_routing_row(Map.put(@enforced, "intent", "ixway/other"))
      plain = seed_routing_row(@interesting)

      {:ok, view, _html} = live(conn, ~p"/routing?profile=ixway/auto&via=traffic")

      assert has_element?(view, "#routing-#{mine}")
      refute has_element?(view, "#routing-#{other}")
      refute has_element?(view, "#routing-#{plain}")

      assert has_element?(view, "#routing-profile-chip", "ixway/auto")
      assert has_element?(view, ~s(#routing-profile-chip-remove[href="/routing?via=traffic"]))

      # The profile rides along when another filter is applied.
      view |> element("#interesting-toggle") |> render_click()
      assert has_element?(view, "#routing-#{mine}")
      refute has_element?(view, "#routing-#{other}")
    end
  end

  describe "drilling" do
    setup :register_and_log_in_user

    # ADR-0064: an attempt's backend is a fleet card; a candidate is a
    # backend and a model, so its cell opens the card and composition
    # narrowed to the pair, under this page's window.
    test "attempts on retired backends open their history and candidates open model composition",
         %{conn: conn} do
      decision =
        Map.put(@interesting, "candidate_states", [
          %{"backend" => "spare", "model" => "router-model", "inflight" => 1}
        ])

      id = seed_routing_row(decision)

      {:ok, view, _html} = live(conn, ~p"/routing")

      assert has_element?(
               view,
               ~s(#routing-#{id} a[href="/requests?backend=primary&via=routing"])
             )

      assert has_element?(view, ~s(#routing-#{id} a[href="/requests?backend=spare&via=routing"]))

      assert has_element?(
               view,
               ~s(#routing-#{id}-candidates a[href="/agents/composition?backend=spare&model=router-model&via=routing&window=week"])
             )
    end

    test "a decision opens its request, and its session chip the key's ledger",
         %{conn: conn} do
      id = seed_routing_row(@interesting)

      key =
        Repo.one!(
          from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(id), select: r.session_id)
        )

      {:ok, view, _html} = live(conn, ~p"/routing")

      assert has_element?(view, ~s(#routing-#{id}-drill[href="/requests/#{id}?via=routing"]))
      assert has_element?(view, ~s(#routing-#{id}-session[href="/requests?session_id=#{key}"]))

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#routing-#{id}-drill") |> render_click()

      {:ok, request, _html} = live(conn, to)
      assert has_element?(request, "#tab-routing")
    end
  end

  describe "following the tail" do
    test "a decision recorded after mount appears without a reload", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/routing")

      id = seed_routing_row(@interesting)

      # Nothing yet: the row exists in the ledger, but the page has not been
      # told to look, which is precisely the old behaviour.
      refute has_element?(view, "#routing-#{id}")

      announce_settled(id)
      assert assigns(view).refresh_pending, "a settled request did not arm a refresh"

      # Standing in for the throttle timer, which is deliberately too long to
      # wait on in a test.
      send(view.pid, :refresh)

      assert has_element?(view, "#routing-#{id}")
      assert has_element?(view, "#routing-#{id}", "Diverted")
      refute assigns(view).refresh_pending
    end

    test "an arriving decision still has to pass the interesting filter", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/routing")

      id = seed_routing_row(@boring)

      announce_settled(id)
      send(view.pid, :refresh)

      # One candidate, one attempt, nothing excluded — it explains nothing, so
      # the filter that was on at mount has to keep it out. A page that
      # prepended whatever the tail announced would show it here.
      refute has_element?(view, "#routing-#{id}")

      # And it is a real, renderable row — the refute above is the filter
      # working, not the seed having failed.
      view |> element("#interesting-toggle") |> render_click()
      assert has_element?(view, "#routing-#{id}")
    end

    test "a refresh adds only what is new: shown rows are kept once, not re-read", %{conn: conn} do
      shown = seed_routing_row(@interesting)

      {:ok, view, _html} = live(conn, ~p"/routing")
      assert has_element?(view, "#routing-#{shown}")

      # Gone from the ledger but still on screen: a full re-read would drop
      # it, so its survival shows the refresh asked only for newer rows.
      Repo.delete_all(from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(shown)))
      fresh = seed_routing_row(@interesting)

      announce_settled(fresh)
      send(view.pid, :refresh)
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#routing-#{shown}")
      assert has_element?(view, "#routing-#{fresh}")

      # A second refresh with nothing new duplicates nothing.
      send(view.pid, :refresh)
      _ = :sys.get_state(view.pid)
      assert length(assigns(view).requests) == 2
      assert length(Enum.uniq_by(assigns(view).requests, & &1.id)) == 2
    end

    test "a filter change reloads the whole window", %{conn: conn} do
      shown = seed_routing_row(@interesting)

      {:ok, view, _html} = live(conn, ~p"/routing")
      Repo.delete_all(from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(shown)))
      assert has_element?(view, "#routing-#{shown}")

      view |> element("#interesting-toggle") |> render_click()
      refute has_element?(view, "#routing-#{shown}")
    end

    test "the list reads only the columns it renders", %{conn: conn} do
      seed_routing_row(@interesting)
      {:ok, view, _html} = live(conn, ~p"/routing")

      [row | _] = assigns(view).requests
      refute Map.has_key?(row, :cost_line_items)
      assert Map.has_key?(row, :routing_decision)
    end

    test "a burst of settled requests costs one ledger query, not one each", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/routing")

      handler = "routing-query-count-#{System.unique_integer([:positive])}"
      test_pid = self()
      view_pid = view.pid

      # A telemetry handler runs in whichever process ran the query, so
      # `self()` here is that process — which is what makes this count the
      # page's own reads and ignore the seeding below, the overview's periodic
      # reconcile, and anything else holding the sandbox connection.
      :telemetry.attach(
        handler,
        [:ixway, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == view_pid and metadata[:source] == "gateway_requests" do
            send(test_pid, :ledger_query)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      ids = Enum.map(1..5, fn _ -> seed_routing_row(@interesting) end)
      Enum.each(ids, &announce_settled/1)

      # Flush the five announcements, then let the single armed refresh run.
      _ = assigns(view)
      send(view.pid, :refresh)
      assert has_element?(view, "#routing-#{List.last(ids)}")

      assert_received :ledger_query
      refute_received :ledger_query, "the tail was re-queried per settled request instead of once"
    end
  end
end
