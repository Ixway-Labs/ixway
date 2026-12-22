defmodule IxwayWeb.RequestShowTest do
  @moduledoc """
  The request inspector, and the one part of it that is not frozen.

  A settled request is immutable, so almost every panel here is correctly
  static. Derivation is the exception: the prefix edge, the session identity
  and the attribution rows are written later by an Oban job, so a request
  opened the instant it settles renders them as absent — and, before the page
  subscribed to `Ixway.Observe.Derive.topic/0`, rendered them as absent
  *forever*. The only transient state on the page was the only state that
  never cleared.

  These tests are paired on purpose. Asserting that a matching event refreshes
  the page proves nothing on its own — a page that reloads on every derivation
  in the gateway passes it too, while re-querying Postgres for traffic that
  has nothing to do with what is on screen. Each test therefore drives the
  database into the *new* state first, so the non-matching half would flip the
  panel if the filter were missing.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{CaptureCodec, Derive, Envelope, RawCapture}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  # Settles a request without deriving it — the state a request is in for the
  # window this page exists to cover.
  defp settled_request(session_key) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: ~U[2026-08-02 12:00:00.000000Z],
      completed_at: ~U[2026-08-02 12:00:01.000000Z],
      first_byte_at: ~U[2026-08-02 12:00:00.500000Z],
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_key, agent_id: nil, parent: nil, source: "client_header"},
      request_body:
        ~s({"model":"inspect-model","messages":) <>
          ~s([{"role":"user","content":"a question worth some tokens in #{session_key}"}]}),
      response_body:
        ~s({"id":"msg_1","model":"inspect-model","role":"assistant","stop_reason":"end_turn",) <>
          ~s("content":[{"type":"text","text":"an answer"}],) <>
          ~s("usage":{"input_tokens":120,"output_tokens":15}}),
      requested_model: "inspect-model",
      resolved_model: "inspect-model",
      backend_id: "inspect-backend",
      egress_path: :passthrough
    })

    Observe.sync()

    Repo.one!(
      from r in "gateway_requests",
        where: r.session_id == ^session_key,
        select: type(r.id, Ecto.UUID)
    )
  end

  # Writes what derivation would write, without broadcasting. Keeping the
  # write and the announcement separate is what lets a test assert on the
  # filter rather than on the job.
  defp mark_derived(request_id) do
    Repo.update_all(
      from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
      set: [derived_at: ~N[2026-08-02 12:00:05], prefix_break: "root"]
    )
  end

  defp flush(view), do: _ = :sys.get_state(view.pid)

  test "compressed captures replay and render the decoded response", %{conn: conn} do
    request_id = settled_request("inspect-compressed")
    capture = Repo.get_by!(RawCapture, gateway_request_id: request_id)
    answer = String.duplicate("a readable captured answer ", 200)

    response =
      capture.response_body
      |> Jason.decode!()
      |> Map.put("content", [%{"type" => "text", "text" => answer}])
      |> Jason.encode!()

    {encoded, codec} = CaptureCodec.pack(response, true)
    assert codec == 1

    capture
    |> Ecto.Changeset.change(response_body: encoded, response_codec: codec)
    |> Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")
    view |> element("#tab-response") |> render_click()
    assert has_element?(view, "#panel-response", String.trim(answer))
    view |> element("#tab-raw") |> render_click()
    assert has_element?(view, "#panel-raw pre", response)
    assert_no_page_diff(view)
  end

  describe "a request without a stored body" do
    setup do
      on_exit(fn -> SettingsCache.delete("gateway.raw_capture") end)
    end

    # Every key can show capture on while the instance switch is off, so
    # the page names the switch rather than pointing at the key.
    test "names the instance switch while it is off", %{conn: conn} do
      {:ok, _} = Settings.put("gateway.raw_capture", false)
      request_id = settled_request("inspect-instance-off")
      refute Repo.get_by(RawCapture, gateway_request_id: request_id)

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}?tab=response")
      assert has_element?(view, "#response-capture-absence", "Instance capture is off")

      assert has_element?(
               view,
               ~s(a#response-capture-absence-setting[href$="#setting-gateway-raw_capture"])
             )

      refute has_element?(view, "#response-unreadable")

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}?tab=raw")
      assert has_element?(view, "#raw-capture-absence", "Instance capture is off")

      # Turned on later, the switch no longer explains a request that ran
      # before; the page lists every cause instead of naming a current one.
      {:ok, _} = Settings.put("gateway.raw_capture", true)

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}?tab=response")
      refute has_element?(view, "#response-capture-absence", "Instance capture is off")
      refute has_element?(view, "#response-capture-absence-setting")
      assert has_element?(view, "#response-capture-absence", "Not stored")

      assert has_element?(
               view,
               "#response-capture-absence-info",
               "instance or key capture was off"
             )
    end

    # Replay raises rather than returning an error when a body has no
    # assembler; the page rescues that, and the body was still stored.
    test "a stored response the page cannot read points at the raw bytes", %{conn: conn} do
      request_id = settled_request("inspect-unreadable")
      assert Repo.get_by(RawCapture, gateway_request_id: request_id)

      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
        set: [ingress_dialect: "ok"]
      )

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}?tab=response")
      assert has_element?(view, "#response-unreadable", "Raw capture shows the stored bytes")
      refute has_element?(view, "#response-not-captured")
    end
  end

  test "an undrived request says so rather than showing an empty prefix panel", %{conn: conn} do
    request_id = settled_request("inspect-a")

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")

    assert has_element?(view, "#prefix-underived")
    refute has_element?(view, "#prefix-derived")

    # The next step is the product's re-run, with the id to give it — not a
    # mix task the reader may have no shell to run.
    assert has_element?(
             view,
             ~s(a#prefix-underived-note-step[href="/configure/instance?tab=operations#operation-card-reingest"])
           )

    assert has_element?(view, "#prefix-underived code", request_id)
    refute has_element?(view, "#prefix-underived", "mix ")
  end

  describe "a Responses continuation in the prefix panel" do
    defp mark_break(request_id, detail) do
      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
        set: [
          derived_at: ~N[2026-08-02 12:00:05],
          prefix_break: "root",
          prefix_break_detail: detail
        ]
      )
    end

    test "a continuation its named request could not measure is not the conversation's first",
         %{conn: conn} do
      parent = settled_request("named-parent")
      request_id = settled_request("named-child")

      mark_break(request_id, %{
        "previous_response" => "negative_delta",
        "previous_response_parent_id" => parent
      })

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")

      refute has_element?(view, "#prefix-derived", "first request of this conversation")
      assert has_element?(view, "#prefix-derived", "smaller than that request")
      assert has_element?(view, ~s(#prefix-derived a[href^="/requests/#{parent}"]))
    end

    test "a request bridged by a referenced item names the request that produced it",
         %{conn: conn} do
      parent = settled_request("referenced-parent")
      request_id = settled_request("referencing-child")

      mark_break(request_id, %{
        "item_reference" => "bridged",
        "item_reference_parent_id" => parent,
        "session_bridge" => parent
      })

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")

      assert has_element?(view, "#prefix-derived", "stored output item (item_reference)")
      assert has_element?(view, ~s(#prefix-derived a[href^="/requests/#{parent}"]))
    end

    test "an unresolved continuation says its parent is unknown", %{conn: conn} do
      request_id = settled_request("unresolved-child")
      mark_break(request_id, %{"previous_response" => "unresolved"})

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")

      refute has_element?(view, "#prefix-derived", "first request of this conversation")
      assert has_element?(view, "#prefix-derived", "has no earlier request for on this key")
    end

    test "a linked continuation names how it was linked", %{conn: conn} do
      parent = settled_request("linked-parent")
      request_id = settled_request("linked-child")

      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
        set: [
          derived_at: ~N[2026-08-02 12:00:05],
          prefix_parent_id: Ecto.UUID.dump!(parent),
          prefix_delta: 20,
          prefix_link: "previous_response"
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")
      assert has_element?(view, "#prefix-derived", "continues its stored response")
      refute has_element?(view, "#prefix-derived", "measured against an earlier request")
    end

    test "a continuation measured up its named chain links the named request",
         %{conn: conn} do
      ancestor = settled_request("chain-ancestor")
      named = settled_request("chain-named")
      request_id = settled_request("chain-child")

      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
        set: [
          derived_at: ~N[2026-08-02 12:00:05],
          prefix_parent_id: Ecto.UUID.dump!(ancestor),
          prefix_delta: 20,
          prefix_link: "previous_response",
          prefix_break_detail: %{
            "previous_response_via" => [named],
            "previous_response_parent_id" => named
          }
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")
      assert has_element?(view, "#prefix-derived", "measured against an earlier request")
      assert has_element?(view, "#prefix-derived", "1 request in between")
      assert has_element?(view, ~s(#prefix-derived a[href^="/requests/#{named}"]))
    end

    test "an ordinary root still reads as the first request", %{conn: conn} do
      request_id = settled_request("plain-root")
      mark_derived(request_id)

      {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")
      assert has_element?(view, "#prefix-derived", "first request of this conversation")
    end
  end

  test "the route strip reads requested to served, with the headline cost and tokens", %{
    conn: conn
  } do
    request_id = settled_request("inspect-route")

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")

    assert has_element?(view, "#request-route-strip #route-requested", "inspect-model")

    # Tokens lead and Cost sits beside them; Streamed reads Yes or No.
    assert has_element?(view, "#request-tokens", "Tokens")
    assert has_element?(view, "#panel-overview", ~r/Streamed\s*(Yes|No)/)

    stats =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(".ix-stats > *")
      |> Enum.map(&LazyHTML.text/1)

    assert [tokens, cost | _] = stats
    assert tokens =~ "Tokens"
    assert cost =~ "Cost"

    assert has_element?(
             view,
             ~s|#request-route-strip a#request-model-composition|,
             "inspect-model"
           )

    assert has_element?(view, "#request-route-strip #request-backend-name", "inspect-backend")
    refute has_element?(view, "#request-backend-fleet")
    assert has_element?(view, "#request-backend-requests")
    # The strip says it once: the Routing panel does not repeat the served model.
    refute has_element?(view, "#panel-overview", "Resolved model")
    assert has_element?(view, "[data-page-ask-context]")
  end

  # ADR-0270: a saving's reference is per request, so the request says which.
  test "the cost basis reads in words, keeping the stored token on hover", %{conn: conn} do
    request_id = settled_request("inspect-cost-basis")

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")

    # No price matched this model, so the basis says so rather than naming
    # the catalogue it never priced from.
    assert has_element?(view, ~s(#panel-overview span[title="unpriced"]), "No price matched")
    refute has_element?(view, "#request-cost-basis", "Catalogue price")
    refute render(view) =~ ~r/>\s*catalog\s*</
  end

  test "the overview names what the baseline was priced against", %{conn: conn} do
    request_id = settled_request("inspect-basis")

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")

    # Served the model it asked for, which has no price: no fallback stands in.
    assert has_element?(view, "#request-baseline-basis", "The model it asked for")
    assert has_element?(view, "#request-baseline-basis", "served as asked, no price")
  end

  # Rendered copy is for a reader of the product, not its design records.
  test "the overview cites no plan section, ADR or complexity class", %{conn: conn} do
    request_id = settled_request("inspect-citations")
    :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")
    text = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

    refute text =~ "§"
    refute text =~ ~r/ADR-\d/
    refute text =~ "O(n"
  end

  test "derivation arriving while the page is open fills the prefix panel", %{conn: conn} do
    # The real path end to end: the Oban worker writes and announces, and the
    # page it never knew about picks it up.
    request_id = settled_request("inspect-b")

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")
    assert has_element?(view, "#prefix-underived")

    :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})
    flush(view)

    assert has_element?(view, "#prefix-derived"),
           "derived state stayed absent after the request was derived"

    refute has_element?(view, "#prefix-underived")
  end

  test "a derivation of a different request does not touch this page", %{conn: conn} do
    request_id = settled_request("inspect-c")
    other_id = settled_request("inspect-d")

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")
    assert has_element?(view, "#prefix-underived")

    # This page's request *is* now derived in the database, so an unfiltered
    # handler would flip the panel on the next event whatever it was about.
    mark_derived(request_id)

    send(view.pid, {:derived, %{request_id: other_id, session_id: Ecto.UUID.generate()}})
    flush(view)

    assert has_element?(view, "#prefix-underived"),
           "an unrelated request's derivation re-queried and re-rendered this page"

    send(view.pid, {:derived, %{request_id: request_id, session_id: Ecto.UUID.generate()}})
    flush(view)

    assert has_element?(view, "#prefix-derived")
  end

  test "a sibling in the same session is still a different request", %{conn: conn} do
    # The near miss: same conversation, same session id on the event, wrong
    # request. Filtering on the session rather than the request would let this
    # through, and would do so on every turn of a live conversation.
    request_id = settled_request("inspect-shared")
    session_id = Ecto.UUID.generate()

    {:ok, view, _html} = live(conn, ~p"/requests/#{request_id}")
    mark_derived(request_id)

    send(view.pid, {:derived, %{request_id: Ecto.UUID.generate(), session_id: session_id}})
    flush(view)

    assert has_element?(view, "#prefix-underived")
  end

  test "a partial catalogue cost reads as a floor, never as a total", %{conn: conn} do
    id = settled_request("partial-#{System.unique_integer([:positive])}")

    Repo.update_all(
      from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(id)),
      set: [
        cost_usd: nil,
        unpriced: true,
        cost_basis: "catalog_partial",
        cost_breakdown: %{
          "coverage" => "partial",
          "priced_usd" => "0.007",
          "unmetered" => ["web_search"],
          "reason" => "fee_unmetered"
        }
      ]
    )

    {:ok, view, _html} = live(conn, ~p"/requests/#{id}")
    assert has_element?(view, "#request-cost-floor", "≥ $0.0070 · partial")
    assert has_element?(view, "#request-cost-floor", "web search fee not metered")
  end

  test "an unknown request redirects rather than crashing", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/requests"}}} =
             live(conn, ~p"/requests/#{Ecto.UUID.generate()}")
  end

  describe "the way back to where the reader came from" do
    test "is the ledger by default, and the drill's origin when one arrived", %{conn: conn} do
      id = settled_request("origin-key")

      {:ok, view, _html} = live(conn, ~p"/requests/#{id}")
      assert has_element?(view, ~s(#scope-via[href="/requests"]), "Requests")

      {:ok, drilled, _html} = live(conn, ~p"/requests/#{id}?via=sessions")
      assert has_element?(drilled, ~s(#scope-via[href="/sessions"]), "Sessions")

      # An origin that is not a nav id is dropped, not rendered.
      {:ok, odd, _html} = live(conn, ~p"/requests/#{id}?via=evil")
      assert has_element?(odd, ~s(#scope-via[href="/requests"]), "Requests")
    end
  end

  describe "the tab is in the URL" do
    test "a link opens the named tab and a tab keeps the origin", %{conn: conn} do
      id = settled_request("tab-key")

      {:ok, view, _html} = live(conn, ~p"/requests/#{id}?via=sessions&tab=routing")
      assert has_element?(view, "#panel-routing")
      assert has_element?(view, ~s(#tab-routing[aria-selected="true"]))

      view |> element("#tab-raw") |> render_click()
      assert_patch(view, ~p"/requests/#{id}?via=sessions&tab=raw")
      assert has_element?(view, "#panel-raw")

      view |> element("#tab-overview") |> render_click()
      assert_patch(view, ~p"/requests/#{id}?via=sessions")
    end

    test "a tab the page does not have opens the overview", %{conn: conn} do
      id = settled_request("tab-odd")

      {:ok, view, _html} = live(conn, ~p"/requests/#{id}?tab=to_existing_atom_bait")
      assert has_element?(view, "#panel-overview")
    end
  end

  describe "the way back to the conversation" do
    @tag :regression
    test "goes to the session page, which is where the graphs are", %{conn: conn} do
      # It used to go to `/requests?session_id=…`, a filtered table. A reader
      # asking for the whole session wants the conversation, and the flame
      # graph and timeline live on the session page.
      session_id = Ixway.TreeCorpus.seed_and_build()

      request =
        Repo.one!(
          from r in Ixway.Observe.RequestRecord,
            where: r.derived_session_id == type(^session_id, :binary_id),
            limit: 1
        )

      {:ok, view, _html} = live(conn, ~p"/requests/#{request.id}")

      assert has_element?(view, ~s(#whole-session[href="/sessions/#{session_id}?via=requests"]))
      refute has_element?(view, "#session-requests")
    end

    test "an underived request offers its requests, not a graph it does not have",
         %{conn: conn} do
      # Derivation runs after settlement, so this is every request's state for
      # its first few seconds. Offering "Whole session" here would link to a
      # page that cannot exist yet.
      id = settled_request("underived-key")

      {:ok, view, _html} = live(conn, ~p"/requests/#{id}")

      refute has_element?(view, "#whole-session")

      assert has_element?(
               view,
               ~s(#session-requests[href="/requests?session_id=underived-key"])
             )
    end
  end

  describe "the routing tab" do
    test "reads the decision as a definition list and keeps the raw JSON collapsed",
         %{conn: conn} do
      id = Ecto.UUID.generate()

      decision = %{
        "resolved_via" => "unit_default_intent",
        "intent" => "ixway/auto",
        "requested_model" => "claude-x",
        "reason" => "strategy",
        "constraints" => %{
          "capability" => "frontier",
          "capability_source" => "requested_model",
          "requested_tier" => "hint",
          "requested_class" => "frontier",
          "floor_reinstated" => "no_cached_verdict",
          "policy" => %{"level" => "unit", "override" => true}
        },
        "candidate_states" => [
          %{"backend" => "local", "model" => "small"},
          %{"backend" => "cloud", "model" => "big"}
        ],
        "candidates" => [
          %{"backend" => "local", "model" => "small"},
          %{"backend" => "cloud", "model" => "big"}
        ],
        "selected" => %{"backend" => "cloud", "model" => "big"},
        "strategy" => %{
          "module" => "Ixway.Gateway.Routing.External",
          "mode" => "enforce",
          "replay" => %{"fallback" => "no_cached_verdict"},
          "ranked" => [
            %{"backend" => "local", "model" => "small"},
            %{"backend" => "cloud", "model" => "big"}
          ],
          "agrees" => true
        },
        "attempts" => [
          %{
            "target" => %{"backend" => "local", "model" => "small"},
            "outcome" => %{"kind" => "diverted", "inflight" => 1, "limit" => 1}
          },
          %{
            "target" => %{"backend" => "cloud", "model" => "big"},
            "outcome" => %{"kind" => "relayed"}
          }
        ],
        "excluded" => [
          %{"target" => %{"backend" => "slow", "model" => "old"}, "reason" => "cooldown"}
        ]
      }

      Repo.insert_all("gateway_requests", [
        %{
          id: Ecto.UUID.dump!(id),
          session_id: "routing-tab",
          requested_model: "claude-x",
          resolved_model: "big",
          status: "ok",
          http_status: 200,
          requested_at: DateTime.utc_now(),
          unpriced: true,
          interrupted: false,
          policy_source: "test",
          idempotency_key: :crypto.hash(:sha256, "routing-tab"),
          chain_id: "routing-tab",
          chain_seq: 1,
          row_hash: :crypto.hash(:sha256, "routing-tab-row"),
          hash_version: 1,
          inserted_at: DateTime.utc_now(),
          routing_decision: decision
        }
      ])

      {:ok, view, _html} = live(conn, ~p"/requests/#{id}")
      view |> element("#tab-routing") |> render_click()

      assert has_element?(
               view,
               "#routing-decision-fields dd",
               "Fell back to declared order (advisory cache cold)"
             )

      assert has_element?(view, "#routing-decision-fields dt", "Routing profile")
      assert has_element?(view, "#routing-decision-fields dd", "ixway/auto")
      assert has_element?(view, "#routing-decision-fields dd", "External router")
      assert has_element?(view, "#routing-decision-fields dd", "Enforce")
      assert has_element?(view, "#routing-decision-fields dd", "Strategy ranking")
      assert has_element?(view, "#routing-decision-fields dd", "requested-tier floor reinstated")
      assert has_element?(view, "#routing-decision-fields dd", "overridden by unit policy")

      assert has_element?(view, "#routing-decision-details", "Attempts, in order")
      assert has_element?(view, "#routing-decision-details", "local/small")
      assert has_element?(view, "#routing-decision-details", "at its declared concurrency limit")
      assert has_element?(view, "#routing-decision-details", "cloud/big")
      assert has_element?(view, "#routing-decision-details", "served this request")

      assert has_element?(
               view,
               "#routing-decision-details",
               "Eligible candidates, in dispatch order"
             )

      assert has_element?(
               view,
               "#routing-decision-details",
               "slow/old: cooling down after failures"
             )

      # The record itself is one click away, never the first thing read.
      assert has_element?(
               view,
               "details#routing-decision-raw:not([open]) summary",
               "Raw decision"
             )

      assert has_element?(view, "details#routing-decision-raw pre", "no_cached_verdict")
    end
  end

  # ADR-0064: the backend's page is its fleet card, the model's is
  # composition narrowed to it, and a chain is the ledger narrowed to it.
  describe "the routing and accounting panels drill" do
    test "backend, model and chain each open their landing", %{conn: conn} do
      config = Application.fetch_env!(:ixway, Ixway.Gateway)

      backend = %{
        id: "inspect-backend",
        engine: :cloud,
        provider: :openai,
        models: ["inspect-model"]
      }

      Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :backends, [backend]))
      Ixway.Gateway.Registry.reload()

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Gateway, config)
        Ixway.Gateway.Registry.reload()
      end)

      id = settled_request("drill-key")

      chain =
        Repo.one!(
          from r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(id), select: r.chain_id
        )

      {:ok, view, _html} = live(conn, ~p"/requests/#{id}")

      assert has_element?(
               view,
               ~s(#request-backend-fleet[href="/fleet?via=requests#backend-inspect-backend"])
             )

      assert has_element?(
               view,
               ~s(#request-backend-requests[href="/requests?backend=inspect-backend&via=requests"])
             )

      assert has_element?(
               view,
               ~s(#request-model-composition[href="/agents/composition?model=inspect-model&via=requests"])
             )

      href = "/requests?chain=#{URI.encode_www_form(chain)}&via=requests&window=all"
      assert has_element?(view, ~s(#request-chain-requests[href="#{href}"]))

      # Every request this node settles joins its one chain, so the row a
      # chain drill must not show is written under another chain by hand.
      other = Ecto.UUID.generate()

      Repo.insert_all("gateway_requests", [
        %{
          id: Ecto.UUID.dump!(other),
          session_id: "other-chain",
          requested_at: DateTime.utc_now(),
          status: "ok",
          http_status: 200,
          unpriced: true,
          interrupted: false,
          policy_source: "test",
          idempotency_key: :crypto.hash(:sha256, "other-chain"),
          chain_id: "elsewhere",
          chain_seq: 1,
          row_hash: :crypto.hash(:sha256, "other-chain-row"),
          hash_version: 1,
          inserted_at: DateTime.utc_now()
        }
      ])

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#request-chain-requests") |> render_click()

      {:ok, requests, _html} = live(conn, to)

      assert has_element?(
               requests,
               "#filter-chip-chain-#{String.replace(chain, ~r/[^A-Za-z0-9_-]+/, "_")}"
             )

      assert has_element?(requests, "#requests-#{id}")
      refute has_element?(requests, "#requests-#{other}")
    end
  end
end
