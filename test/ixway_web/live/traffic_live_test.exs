defmodule IxwayWeb.TrafficLiveTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  alias Ixway.Fleet.{PlacementExplanation, Snapshot, Traffic}
  alias Ixway.Gateway.{Backend, Dispatch, FleetDepth, InFlight, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "map-local",
          engine: :ollama,
          provider: :ollama,
          models: ["local"],
          max_parallel: 1
        },
        %{id: "map-cloud", engine: :cloud, provider: :openai, models: ["cloud"]}
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  test "phones open in the list and can switch to the map", %{conn: conn} do
    {:ok, view, _html} =
      conn |> put_connect_params(%{"compact_viewport" => true}) |> live(~p"/gateway")

    assert has_element?(view, ~s(#traffic-display-list[aria-pressed="true"]))
    refute has_element?(view, "#traffic-map")
    view |> element("#traffic-display-map") |> render_click()
    assert has_element?(view, "#traffic-map")
  end

  test "map uses real runtime depths and exposes selection, filters and pause", %{conn: conn} do
    lease = InFlight.checkout("map-local")
    on_exit(fn -> InFlight.checkin(lease) end)
    {:ok, view, _} = live(conn, ~p"/gateway")
    assert has_element?(view, "h1", "Gateway overview")
    assert has_element?(view, "[data-page-ask-context]")
    assert has_element?(view, "#traffic-health", "Local in flight")
    assert has_element?(view, "#traffic-node-map-local title", "1 in flight")
    assert has_element?(view, "#traffic-node-map-cloud")
    assert has_element?(view, "#traffic-map .traffic-caption-node", "INCOMING REQUESTS")
    assert has_element?(view, "#traffic-map .traffic-caption-node", "DURABLE BATCH QUEUE")

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#traffic-map-hook")
           |> LazyHTML.attribute("data-config")
           |> hd()
           |> JSON.decode!()
           |> Map.fetch!("wheel") == "pan"

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#traffic-map .traffic-caption-node > rect")
           |> Enum.count() == 2

    assert has_element?(view, "#destination-detail h2", "All backends")
    assert has_element?(view, "#destination-detail", "Mean in flight")
    refute has_element?(view, "#traffic-map-panel h2", "Gateway → destinations")
    view |> element("#traffic-node-map-local") |> render_click()
    assert has_element?(view, "#destination-detail", "map-local")
    assert has_element?(view, "#destination-detail", "Engine/provider queue depth is unavailable")
    view |> element("#traffic-filter-cloud") |> render_click()
    refute has_element?(view, "#traffic-node-map-local")
    assert has_element?(view, "#traffic-node-map-cloud")
    view |> element("#traffic-display-list") |> render_click()
    assert has_element?(view, "#traffic-destinations", "map-cloud")
    view |> element("#traffic-pause") |> render_click()
    assert has_element?(view, "#traffic-flow[data-paused=true]")
    InFlight.checkin(lease)
    send(view.pid, :refresh)
    view |> element("#traffic-filter-all") |> render_click()
    view |> element("#traffic-display-map") |> render_click()
    assert has_element?(view, "#traffic-node-map-local title", "1 in flight")
    view |> element("#traffic-pause") |> render_click()
    assert has_element?(view, "#traffic-node-map-local title", "0 in flight")
    timer = :sys.get_state(view.pid).socket.assigns.timer
    send(view.pid, :refresh)
    render(view)
    assert Process.read_timer(timer) == false
    render_async(view)
    assert has_element?(view, "#traffic-batches", "Configured worker slots / node")
  end

  test "traffic is read-only: no routing editor mounts, a summary and Configure links stand in",
       %{
         conn: conn
       } do
    {:ok, view, _} = live(conn, ~p"/gateway")

    for id <- ~w(routing-profile-setup route-economics system-one-setup system-one-campaign-setup
                 traffic-routing-profiles routing-glossary) do
      refute has_element?(view, "##{id}"), "#{id} should not render on Traffic"
    end

    assert has_element?(view, "#traffic-destination-search[phx-change=search]")
    doc = view |> render() |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(doc, "#traffic-flow form")) ==
             Enum.count(LazyHTML.query(doc, "#performance form")) + 1

    assert has_element?(view, "#traffic-routing-profiles-summary", "No routing profiles")
    assert has_element?(view, ~s(#traffic-configure-routing[href="/configure/routing"]))
    refute has_element?(view, "#traffic-configure-backends")
    assert has_element?(view, "#traffic-map-panel #traffic-pause")
  end

  test "the summary counts profiles and those in enforce mode", %{conn: conn} do
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(Application.get_env(:ixway, Ixway.Gateway), :intents, [
        %{
          name: "ixway/a",
          mode: :enforce,
          capability: :standard,
          targets: [%{backend: "map-local", model: "local"}]
        },
        %{
          name: "ixway/b",
          capability: :standard,
          targets: [%{backend: "map-local", model: "local"}]
        }
      ])
    )

    Registry.reload()
    {:ok, view, _} = live(conn, ~p"/gateway")

    assert has_element?(
             view,
             "#traffic-routing-profiles-summary",
             "2 routing profiles · 1 in enforce mode"
           )
  end

  test "with no backend at all, the empty state links to where backends are added", %{conn: conn} do
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(Application.get_env(:ixway, Ixway.Gateway), :backends, [])
    )

    Registry.reload()

    {:ok, view, _} = live(conn, ~p"/gateway")

    assert has_element?(view, ~s(#traffic-empty #traffic-empty-add-backend[href="/fleet"]))
    refute has_element?(view, ~s(#traffic-empty a[href="/configure/providers"]))
  end

  test "a filter that hides every backend offers to show them all again", %{conn: conn} do
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.update!(
        Application.get_env(:ixway, Ixway.Gateway),
        :backends,
        &Enum.reject(&1, fn backend -> backend.id == "map-cloud" end)
      )
    )

    Registry.reload()

    {:ok, view, _} = live(conn, ~p"/gateway")
    view |> element("#traffic-filter-cloud") |> render_click()

    assert has_element?(
             view,
             ~s(#traffic-empty [data-reason="filtered"]),
             "No destinations to show"
           )

    view |> element("#traffic-empty-show-all") |> render_click()
    assert has_element?(view, "#traffic-node-map-local")
  end

  test "shared-resource waiters are counted once and unknown locality stays separate", %{
    conn: conn
  } do
    {:ok, backend} = Registry.backend("map-local")
    Registry.put_backend(%{backend | resource_group: "shared-ui"})
    Registry.put_backend(%{backend | id: "map-sibling", resource_group: "shared-ui"})

    Registry.put_backend(%Backend{
      id: "map-unknown",
      engine: :vllm,
      location: :unknown,
      models: ["m"]
    })

    :ets.insert(Ixway.Gateway.Dispatch.Waits, {"resource:shared-ui", 3})
    on_exit(fn -> :ets.delete(Ixway.Gateway.Dispatch.Waits, "resource:shared-ui") end)
    {:ok, view, _} = live(conn, ~p"/gateway")
    # Waiting is stated once, in Live load; the hub states the settle count.
    assert has_element?(view, "#traffic-health-waiting", ~r/^\s*3\s*$/)
    refute has_element?(view, ".traffic-hub", "waiting")
    assert has_element?(view, ".traffic-hub", "settled · last 10s")
    assert has_element?(view, "#traffic-unknown-location", "unknown execution location")
    view |> element("#traffic-filter-unknown") |> render_click()
    assert has_element?(view, "#traffic-node-map-unknown.traffic-unknown")
    refute has_element?(view, "#traffic-node-map-local")
    view |> element("#traffic-node-map-unknown") |> render_click()
    assert has_element?(view, "#traffic-resource-reservation", "map-unknown")

    assert has_element?(
             view,
             "#traffic-engine-observation",
             "Engine/provider queue depth is unavailable"
           )
  end

  test "recent measurements disclose unpriced usage and missing samples", %{conn: conn} do
    send(
      Traffic,
      {:gateway_request,
       %{
         backend_id: "map-cloud",
         unpriced: true,
         output_tokens: nil,
         ttft_ms: nil,
         duration_ms: 2500,
         interrupted: true
       }}
    )

    assert {:ok, _} = Traffic.snapshot()
    {:ok, view, _} = live(conn, ~p"/gateway")
    view |> element("#traffic-node-map-cloud") |> render_click()
    assert has_element?(view, "#traffic-recent-metrics", "UNPRICED requests")
    assert has_element?(view, "#traffic-recent-metrics", "2.5s")
    assert has_element?(view, "#traffic-recent-metrics", "0 TTFT, 1 duration samples")
    assert has_element?(view, "#traffic-recent-metrics", "Missing token usage")
    # Nothing priced is not $0.00.
    assert has_element?(view, "#traffic-detail-spend", "Nothing priced")
    refute has_element?(view, "#traffic-detail-spend", "$0.00")
  end

  test "spend labels the parts the pricing policy supplied", %{conn: conn} do
    for row <- [
          %{cost_usd: "1.25", cost_basis: "estimated_api_equivalent"},
          %{cost_usd: "0", cost_basis: "policy_zero"}
        ] do
      send(
        Traffic,
        {:gateway_request, Map.merge(%{backend_id: "map-local", unpriced: false}, row)}
      )
    end

    assert {:ok, _} = Traffic.snapshot()
    {:ok, view, _} = live(conn, ~p"/gateway")
    view |> element("#traffic-node-map-local") |> render_click()

    assert has_element?(
             view,
             "#traffic-detail-spend",
             "incl. $1.25 estimated, not billed · 1 at $0.00 by pricing policy"
           )
  end

  test "fresh peer depth is included and stale peer depth is excluded", %{conn: conn} do
    # A peer's snapshot through the real topic, and a mirror row whose
    # freshness bound has passed — the reader must count the first and fail
    # open on the second.
    Phoenix.PubSub.broadcast(
      Ixway.PubSub,
      FleetDepth.topic(),
      {:fleet_depth_snapshot, :traffic_peer, %{"map-local" => 4}}
    )

    _ = :sys.get_state(FleetDepth)
    now = System.monotonic_time(:millisecond)
    :ets.insert(FleetDepth.table(), {"map-cloud", 20, now - 1})
    on_exit(&FleetDepth.reset/0)

    {:ok, view, _} = live(conn, ~p"/gateway")
    assert has_element?(view, "#traffic-node-map-local title", "4 in flight")
    # Anchored, so a stale "20 in flight" cannot pass as a substring match.
    assert has_element?(view, "#traffic-node-map-cloud title", ~r/· 0 in flight/)
  end

  test "a real dispatch waiter is counted separately from upstream activity" do
    assert {:ok, _} = Settings.put("routing.dispatch", %{"map-local" => %{"limit" => 1}})
    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    {:ok, lease, 0} = Dispatch.acquire("map-local", :interactive, 0)
    on_exit(fn -> Dispatch.release(lease) end)
    parent = self()

    start_supervised!(
      {Task,
       fn -> send(parent, {:dispatch_result, Dispatch.acquire("map-local", :batch, 1000)}) end}
    )

    eventually(fn -> Dispatch.snapshot("map-local").queued == 1 end)
    local = Enum.find(Snapshot.runtime(), &(&1.id == "map-local"))
    assert local.queued == 1
    assert local.in_flight == 0
    Dispatch.release(lease)
    assert_receive {:dispatch_result, {:ok, waiting_lease, _wait_ms}}, 1_000
    Dispatch.release(waiting_lease)
    eventually(fn -> Dispatch.snapshot("map-local").queued == 0 end)
  end

  test "placement evidence explains shadow, failures and missing telemetry without displaying error secrets",
       %{conn: conn} do
    first = %{"backend" => "map-local", "model" => "local"}
    second = %{"backend" => "map-sibling", "model" => "local"}

    decision = %{
      "intent" => "mixed-gpus",
      "selected" => first,
      "constraints" => %{"capability" => "standard", "residency" => "local_only"},
      "attempts" => [
        %{
          "target" => first,
          "outcome" => %{"kind" => "connect_error", "reason" => "private-error-secret"}
        }
      ],
      "feature_values" => %{
        "replica_placement" => %{
          "mode" => "shadow",
          "declared" => [first, second],
          "ranked" => [second, first],
          "local_first" => true,
          "groups" => [
            %{
              "fallback" => "incomplete_work_or_performance",
              "facts" => [
                %{
                  "target" => first,
                  "engine_capacity" => %{"status" => "stale"},
                  "gateway_work" => %{"complete" => false}
                }
              ]
            }
          ]
        }
      }
    }

    id = seed_placement_row(decision)
    {:ok, view, _} = live(conn, ~p"/gateway")
    render_async(view)
    assert has_element?(view, "#traffic-placement-summary", "Shadow head changes")

    assert has_element?(
             view,
             "#traffic-placement-decisions a[href='/requests/#{id}?via=traffic']",
             "Open recorded request #{id}"
           )

    assert has_element?(view, "#traffic-placement-coverage", "do not measure speedup or savings")
    view |> element("#traffic-placement-inspect-#{id}") |> render_click()
    assert has_element?(view, "#traffic-placement-detail", "proposal was not enforced")
    assert has_element?(view, "#traffic-placement-detail", "no relay was recorded")
    assert has_element?(view, "#traffic-placement-detail", "Local-only residency")
    assert has_element?(view, "#traffic-placement-detail", "Stale at decision")
    assert has_element?(view, "#traffic-placement-next-steps a[href='/fleet']")
    refute render(view) =~ "private-error-secret"
    assert has_element?(view, "#traffic-placement-detail a[href='/requests/#{id}?via=traffic']")
  end

  test "the page states one live scope line", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/gateway")

    assert has_element?(
             view,
             "#traffic-scope",
             ~r/^live · .*destination.* · updated \d\d:\d\d:\d\d/
           )
  end

  test "a timer change with the same measurements needs no page patch", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/gateway")
    render_async(view)
    assert_no_page_diff(view, timer: make_ref())
  end

  test "the hub's mark shows the last ten seconds across destinations regardless of filter", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/gateway")
    render_async(view)
    view |> element("#traffic-pause") |> render_click()
    assigns = :sys.get_state(view.pid).socket.assigns

    # Fixed clock and counts: another test's settlements and expiring buckets
    # must not supply this test's baseline. The old live comparison failed at
    # 3.7 + 0.4 > 4.1 because of binary floating-point addition.
    old = Traffic.record(Traffic.new(90), %{backend_id: "map-local"}, 90)

    before =
      Enum.reduce(1..37, old, fn _, state ->
        Traffic.record(state, %{backend_id: "map-local"}, 100)
      end)

    after_four =
      Enum.reduce(1..4, before, fn _, state ->
        Traffic.record(state, %{backend_id: "map-cloud"}, 101)
      end)

    assert fixture_hub_rate(assigns, before, 100) == "3.7"
    assert fixture_hub_rate(assigns, after_four, 101) == "4.1"

    for filter <- ["local", "cloud"] do
      assert fixture_hub_rate(Map.put(assigns, :filter, filter), after_four, 101) == "4.1"
    end

    assert fixture_hub_rate(assigns, after_four, 110) == "0.4"
    assert fixture_hub_rate(assigns, after_four, 111) == "0.0"

    assert fixture_hub_rate(Map.put(assigns, :traffic_unavailable, true), after_four, 101) ==
             "0.0"
  end

  test "pausing freezes the hub's displayed rate while settlements continue", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/gateway")
    render_async(view)
    assert has_element?(view, ~s(#traffic-hub-mark[phx-hook=FlowMark][data-paused=false]))
    refute has_element?(view, ".traffic-hub text", "ixway")
    view |> element("#traffic-pause") |> render_click()
    before = hub_rate(render(view))

    for _ <- 1..4 do
      send(Traffic, {:gateway_request, %{backend_id: "map-local", duration_ms: 40}})
    end

    assert {:ok, _} = Traffic.snapshot()
    send(view.pid, :refresh)
    assert hub_rate(render(view)) == before
    assert has_element?(view, ~s(#traffic-hub-mark[data-paused=true]))
  end

  defp fixture_hub_rate(assigns, state, now) do
    assigns = Map.put(assigns, :traffic, Traffic.project(state, now))
    hub_rate(render_component(&IxwayWeb.TrafficLive.render/1, assigns))
  end

  defp hub_rate(html) do
    [rate] =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#traffic-hub-mark")
      |> LazyHTML.attribute("data-rate")

    rate
  end

  test "pause freezes the recorded decision sample and resume reloads it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/gateway")
    render_async(view)
    view |> element("#traffic-pause") |> render_click()
    id = seed_placement_row(%{"selected" => %{"backend" => "map-local", "model" => "local"}})
    send(view.pid, :refresh)
    refute has_element?(view, "#traffic-placement-inspect-#{id}")
    view |> element("#traffic-pause") |> render_click()
    render_async(view)
    assert has_element?(view, "#traffic-placement-inspect-#{id}")

    # Events may inspect only the authorized sample already displayed; they
    # never turn a user-supplied id into an unbounded database read.
    render_click(view, "inspect_request", %{"id" => Ecto.UUID.generate()})
    refute has_element?(view, "#traffic-placement-detail")
  end

  test "placement read projects metadata only and bounds the time window and rows" do
    now = DateTime.utc_now()
    ids = for _ <- 1..102, do: seed_placement_row(%{}, DateTime.add(now, -1, :second))
    old = seed_placement_row(%{}, DateTime.add(now, -901, :second))
    future = seed_placement_row(%{}, DateTime.add(now, 60, :second))
    sample = PlacementExplanation.recent(now)
    assert sample.summary.sampled == 100
    assert length(sample.rows) == 100
    assert Enum.all?(sample.rows, &(&1.id in ids))
    refute Enum.any?(sample.rows, &(&1.id in [old, future]))
    refute Map.has_key?(hd(sample.rows), :routing_decision)
    refute Map.has_key?(hd(sample.rows), :session_id)
  end

  test "recorded first-byte clocks distinguish client waits from the served upstream attempt" do
    at = DateTime.add(DateTime.utc_now(), -5, :second)
    id = seed_placement_row(%{}, at)

    Repo.update_all(
      from(r in Ixway.Observe.RequestRecord, where: r.id == ^id),
      set: [
        upstream_started_at: DateTime.add(at, 500, :millisecond),
        first_byte_at: DateTime.add(at, 1500, :millisecond)
      ]
    )

    row = Enum.find(PlacementExplanation.recent().rows, &(&1.id == id))
    assert row.ttft_ms == 1500
    assert row.upstream_ttft_ms == 1000

    unknown = seed_placement_row(%{}, at)
    unknown_row = Enum.find(PlacementExplanation.recent().rows, &(&1.id == unknown))
    assert unknown_row.ttft_ms == nil
    assert unknown_row.upstream_ttft_ms == nil
  end

  test "an inspected immutable decision survives replacement of the recent sample", %{conn: conn} do
    id = seed_placement_row(%{"selected" => %{"backend" => "map-local", "model" => "local"}})
    {:ok, view, _} = live(conn, ~p"/gateway")
    render_async(view)
    view |> element("#traffic-placement-inspect-#{id}") |> render_click()
    assert has_element?(view, "#traffic-placement-detail a[href='/requests/#{id}?via=traffic']")

    # The newest100 sample is a moving window; its replacement must not
    # erase the saved evidence the operator is currently reading.
    view |> element("#traffic-pause") |> render_click()
    for _ <- 1..100, do: seed_placement_row(%{})
    view |> element("#traffic-pause") |> render_click()
    render_async(view)
    refute has_element?(view, "#traffic-placement-inspect-#{id}")
    assert has_element?(view, "#traffic-placement-detail a[href='/requests/#{id}?via=traffic']")
  end

  defp seed_placement_row(decision, at \\ DateTime.utc_now()) do
    id = Ecto.UUID.generate()
    seq = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        session_id: "placement-#{seq}",
        requested_model: "local",
        resolved_model: "local",
        status: "ok",
        http_status: 200,
        requested_at: at,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "placement-key-#{seq}"),
        chain_id: "placement-test-#{seq}",
        chain_seq: seq,
        row_hash: :crypto.hash(:sha256, "placement-row-#{seq}"),
        hash_version: 1,
        inserted_at: at,
        routing_decision: decision
      }
    ])

    id
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, attempts) do
    if fun.(),
      do: :ok,
      else:
        (
          ref = make_ref()
          Process.send_after(self(), {:retry, ref}, 5)
          assert_receive {:retry, ^ref}, 1_000
          eventually(fun, attempts - 1)
        )
  end
end
