defmodule IxwayWeb.FleetLiveTest do
  @moduledoc """
  The fleet page's tables drill (ADR-0064 §2.9): a
  capability row lands on its backend's card and opens the pair's
  composition; an alias opens the ledger by requested model and its
  targets land on their cards; a displacement row lands on its card and
  opens the ledger for that backend over the week the panel measures.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Fleet.Snapshot
  alias Ixway.Gateway.{Capability, Dispatch, EngineCapacity, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Query.Filter
  alias IxwayWeb.Drill

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "fleet-local",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["fleet-model"],
          priority: 10
        }
      ],
      aliases: [
        %{name: "fleet-alias", targets: [%{backend: "fleet-local", model: "fleet-model"}]}
      ],
      intents: [],
      baseline: nil
    )

    :ok = Registry.reload()
    Capability.put("fleet-local", "fleet-model", [:completion], :verified)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Observe.sync()
    end)

    :ok
  end

  defp settle!(attrs) do
    at = DateTime.utc_now()

    Observe.emit(
      struct!(
        %Envelope{
          ingress_dialect: :anthropic,
          method: "POST",
          path: "/v1/messages",
          requested_at: at,
          upstream_started_at: at,
          first_byte_at: DateTime.add(at, 500, :millisecond),
          completed_at: DateTime.add(at, 600, :millisecond),
          status: :ok,
          http_status: 200,
          stream: true,
          requested_model: "fleet-model",
          resolved_model: "fleet-model",
          backend_id: "fleet-local",
          inflight_at_dispatch: 0,
          session: %{
            id: "fleet-#{System.unique_integer([:positive])}",
            agent_id: nil,
            parent: nil,
            source: "client_header"
          },
          request_body: ~s({"model":"fleet-model","messages":[]}),
          egress_path: :passthrough
        },
        attrs
      )
    )
  end

  test "each backend is one row: a status word, an in-flight meter and an error spark", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/fleet")

    row = ".masu-row:has(#backend-health-table-row-fleet-local)"
    assert has_element?(view, row, "Ready")
    refute has_element?(view, row, "idle")
    refute has_element?(view, row <> " .progress")
    assert has_element?(view, row <> " [data-side]")
    assert has_element?(view, row <> " a[href='#backend-fleet-local']", "fleet-local")
    assert has_element?(view, row <> " #health-meter-fleet-local")
    assert has_element?(view, row <> " #health-spark-fleet-local")

    assert has_element?(
             view,
             ~s(a[href="/configure/routing?tab=advanced#setting-routing-dispatch"])
           )

    assert has_element?(
             view,
             "#backend-health-table [role=columnheader][data-key=status][aria-sort]"
           )

    assert has_element?(view, "[data-page-ask-context]")
  end

  test "the capabilities table sorts by its headers", %{conn: conn} do
    Capability.put("fleet-local", "a-model", [:completion], :declared)
    {:ok, view, _html} = live(conn, ~p"/fleet")

    grid = IxwayWeb.GridHelpers.grid_id(view, "fleet-capabilities")

    models = fn ->
      Enum.map(IxwayWeb.GridHelpers.page_rows(view, "fleet-capabilities"), & &1["model"])
    end

    Masu.Test.sort(view, grid, {"model", :asc})
    ascending = models.()
    assert "a-model" in ascending
    assert ascending == Enum.sort(ascending)

    Masu.Test.sort(view, grid, {"model", :desc})
    assert models.() == Enum.reverse(ascending)
  end

  test "failed engine metadata remains visible with useful guidance and never crashes rendering",
       %{conn: conn} do
    poller = Process.whereis(Ixway.Fleet.EnginePoller)
    :sys.suspend(poller)
    on_exit(fn -> if Process.alive?(poller), do: :sys.resume(poller) end)
    {:ok, backend} = Registry.backend("fleet-local")
    backend = %{backend | telemetry: %{"enabled" => true, "adapter" => "ollama"}}
    Registry.put_backend(backend)
    generation = {System.system_time(:microsecond), System.unique_integer([:positive])}
    frame = EngineCapacity.envelope(backend, {:error, :unauthorized}, generation, 1)
    assert :ok = EngineCapacity.ingest_batch([frame])
    {:ok, view, _} = live(conn, ~p"/fleet")
    assert has_element?(view, "#backend-fleet-local-observations", "poll failed")

    assert has_element?(
             view,
             "#backend-fleet-local-observations",
             "refused metadata authentication"
           )

    assert has_element?(view, "#backend-fleet-local-observations", "Adapter ollama")
    assert has_element?(view, "#backend-fleet-local-observations", "Engine queued: —")
    assert has_element?(view, "#backend-fleet-local-reservation", "not configured")
  end

  test "dynamic reservation separates the resource ceiling from reported and expired grants",
       %{conn: conn} do
    allocation = Process.whereis(Ixway.Routing.Allocation)
    :sys.suspend(allocation)
    on_exit(fn -> if Process.alive?(allocation), do: :sys.resume(allocation) end)
    {:ok, backend} = Registry.backend("fleet-local")
    group = "fleet-grant-#{System.unique_integer([:positive])}"
    key = "resource:" <> group
    Registry.put_backend(%{backend | resource_group: group})
    config = %{"limit" => 4, "dynamic" => true}
    assert {:ok, _} = Settings.put("routing.dispatch", %{key => config})

    on_exit(fn ->
      SettingsCache.delete("routing.dispatch")
      :ets.delete(Ixway.Gateway.Dispatch.Counts, key)
      :ets.delete(Ixway.Gateway.Dispatch.Waits, key)
    end)

    Dispatch.install_grant(key, config, 1, 3, System.monotonic_time(:millisecond) - 1)
    runtime = Enum.find(Snapshot.runtime(), &(&1.id == backend.id))
    assert is_nil(runtime.dispatch.local_limit)
    assert runtime.dispatch.grant_expires_in_ms == 0
    {:ok, view, _} = live(conn, ~p"/fleet")
    selector = "#backend-fleet-local-reservation"
    assert has_element?(view, selector <> "-meter [data-label]", "reported grant")
    assert has_element?(view, selector <> "-meter [data-reading]", "of —")
    assert has_element?(view, selector, "Grant expiry: 0ms")
    assert has_element?(view, selector, "Cluster resource ceiling: 4")
    refute has_element?(view, selector <> "-meter [data-reading]", "3 of")

    Dispatch.install_grant(key, config, 2, 2, System.monotonic_time(:millisecond) + 60_000)
    send(view.pid, :refresh)
    render(view)
    assert has_element?(view, selector <> "-meter [data-reading]", "0 of 2")
    assert has_element?(view, selector <> "-meter [data-status]", "0.0% used")
    assert has_element?(view, selector, "fence matches the current policy")
    assert has_element?(view, selector, "Cluster resource ceiling: 4")
  end

  test "bare static limits apply per gateway and hardware facts do not activate request pricing",
       %{conn: conn} do
    {:ok, backend} = Registry.backend("fleet-local")

    Registry.put_backend(%{
      backend
      | max_parallel: 1,
        cost_model: %{
          idle_watts: 10,
          peak_watts: 100,
          usd_per_kwh: 0.20,
          capital_usd: 2_000,
          amortization_months: 36
        }
    })

    assert {:ok, _} = Settings.put("routing.dispatch", %{backend.id => %{"limit" => 1}})
    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    runtime = Enum.find(Snapshot.runtime(), &(&1.id == backend.id))
    assert runtime.dispatch.scope == :per_node
    assert runtime.dispatch.local_limit == 1
    {:ok, view, _} = live(conn, ~p"/fleet")
    selector = "#backend-fleet-local-reservation"
    assert has_element?(view, selector, "Per-gateway ceiling: 1")
    assert has_element?(view, selector, "Each gateway may admit this limit independently")
    assert has_element?(view, selector, "Configure disjoint node_limits or dynamic grants")
    refute has_element?(view, selector, "Cluster resource ceiling: 1")
    assert has_element?(view, "#backend-fleet-local", "UNPRICED — request allocation unproven")

    assert {:ok, _} =
             Settings.put("routing.dispatch", %{
               backend.id => %{"limit" => 1, "node_limits" => %{to_string(node()) => 1}}
             })

    send(view.pid, :refresh)
    render(view)
    runtime = Enum.find(Snapshot.runtime(), &(&1.id == backend.id))
    assert runtime.dispatch.scope == :cluster
    assert has_element?(view, selector, "Cluster resource ceiling: 1")
    refute has_element?(view, selector, "Per-gateway ceiling: 1")
  end

  test "an endpoint inherits its shared resource hardware budget in cost disclosures", %{
    conn: conn
  } do
    {:ok, backend} = Registry.backend("fleet-local")
    backend = %{backend | resource_group: "fleet-shared-budget"}
    Registry.put_backend(backend)

    model = %{
      idle_watts: 10,
      peak_watts: 100,
      usd_per_kwh: 0.20,
      capital_usd: 2_000,
      amortization_months: 36
    }

    Registry.put_backend(%{backend | id: "fleet-budget-owner", cost_model: model})
    assert {:ok, %{cost_model: nil}} = Registry.backend("fleet-local")
    runtime = Enum.find(Snapshot.runtime(), &(&1.id == backend.id))
    assert runtime.resource_cost_model == model

    {:ok, view, _} = live(conn, ~p"/fleet")
    selector = "#backend-fleet-local"
    assert has_element?(view, selector, "UNPRICED — request allocation unproven")
    assert has_element?(view, selector, "shared resource's hardware budget")
    refute has_element?(view, selector, "no resource hardware declaration")
    refute has_element?(view, selector, "Configured token rates retain their pricing authority")
  end

  test "an automatic resource handoff is distinguished from manual drain and cannot be resumed early",
       %{conn: conn} do
    {:ok, backend} = Registry.backend("fleet-local")
    Registry.put_backend(%{backend | lifecycle: :draining})
    snapshot = Registry.snapshot()

    Registry.restore(
      Map.put(snapshot, :pending_resource_transitions, [
        %{
          backend: backend.id,
          from: backend.id,
          to: "resource:next-gpu",
          reason: :local_work_outstanding
        }
      ])
    )

    {:ok, editor, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    assert has_element?(editor, "#connection-fleet-local-handoff", "resumes automatically")
    assert has_element?(editor, "#connection-fleet-local-resume[disabled]")
    {:ok, view, _} = live(conn, ~p"/fleet")
    assert has_element?(view, "#backend-fleet-local-handoff", "differs from a manual Drain")
  end

  test "Fleet mounts no provider editor and links to Configure", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/fleet")

    refute has_element?(view, "#backend-management")
    refute has_element?(view, "#new-provider")
    refute has_element?(view, "#fleet-calibration-form")
    assert has_element?(view, "#backends-config-summary-text", "backend")

    assert has_element?(
             view,
             ~s(#backends-configure-backends[href="/configure/providers"]),
             "Configure providers"
           )

    assert has_element?(view, ~s(#backends-configure-pricing[href="/configure/pricing"]))
  end

  test "the learned latency gate panel loads its evaluations and renders them", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/fleet")
    render_async(view)
    assert has_element?(view, "#latency-gate #latency-gate-empty")

    Ixway.Repo.insert!(%Ixway.Latency.ModelEvaluation{
      backend_id: "fleet-local",
      algorithm_version: "v1",
      feature_schema: [],
      model: %{},
      window_start: DateTime.add(DateTime.utc_now(), -3600),
      window_end: DateTime.utc_now(),
      train_samples: 80,
      test_samples: 20,
      analytic_mape: 0.4,
      learned_mape: 0.2,
      accepted: true
    })

    {:ok, view, _} = live(conn, ~p"/fleet")
    render_async(view)
    refute has_element?(view, "#latency-gate-empty")
    assert has_element?(view, "#latency-gate-evaluations", "fleet-local")
    assert has_element?(view, "#latency-gate-evaluations", "active")
  end

  test "a capability row lands on its card and opens the pair's composition", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/fleet")

    href =
      Drill.to(
        {:composition,
         Filter.new(:requests)
         |> Filter.put({:backend, :eq, "fleet-local"})
         |> Filter.put({:model, :eq, "fleet-model"})},
        %{window: :week, via: :backends}
      )

    row = ".masu-row:has(#fleet-capabilities-row-fleet-local-fleet-model)"
    assert has_element?(view, row <> ~s( a[href="#backend-fleet-local"]))
    assert has_element?(view, row <> ~s( a[data-row-link][href="#{href}"]))
    assert has_element?(view, "#backend-fleet-local")

    {:ok, composition, _html} = live(conn, href)
    assert has_element?(composition, "#filter-chip-backend-fleet-local")
    assert has_element?(composition, "#filter-chip-model-fleet-model")
    assert has_element?(composition, ~s(#scope-via[href="/fleet?window=week"]), "Providers")
  end

  test "an alias opens the ledger by requested model; its targets land on their cards", %{
    conn: conn
  } do
    settle!(
      session: %{id: "fleet-by-alias", agent_id: nil, parent: nil, source: "client_header"},
      requested_model: "fleet-alias"
    )

    settle!(session: %{id: "fleet-by-name", agent_id: nil, parent: nil, source: "client_header"})
    Observe.sync()

    {:ok, view, _html} = live(conn, ~p"/fleet")

    href = "/requests?requested_model=fleet-alias&via=backends&window=week"
    row = ".masu-row:has(#fleet-aliases-row-fleet-alias)"
    assert has_element?(view, row <> ~s( a[data-row-link][href="#{href}"]))
    assert has_element?(view, row <> ~s( a[href="#backend-fleet-local"]))

    {:error, {:live_redirect, %{to: to}}} =
      view |> element(row <> " a[data-row-link]") |> render_click()

    {:ok, requests, _html} = live(conn, to)
    assert has_element?(requests, "#filter-chip-requested_model-fleet-alias", "fleet-alias")
    refute has_element?(requests, "#filter-invalid")
    assert has_element?(requests, ~s(#requests-table [title="fleet-by-alias"]))
    refute has_element?(requests, ~s(#requests-table [title="fleet-by-name"]))
  end

  test "a displacement row lands on its card and opens the backend's week of requests", %{
    conn: conn
  } do
    for _ <- 1..3, do: settle!([])
    settle!(inflight_at_dispatch: 1, first_byte_at: DateTime.add(DateTime.utc_now(), 2, :second))
    Observe.sync()

    {:ok, view, _html} = live(conn, ~p"/fleet")

    href = "/requests?backend=fleet-local&via=backends&window=week"

    assert has_element?(
             view,
             ~s|.masu-row:has(#fleet-displacement-row-fleet-local) a[href="#backend-fleet-local"]|
           )

    assert has_element?(view, ~s(a#displacement-fleet-local-drill[href="#{href}"]))

    {:error, {:live_redirect, %{to: to}}} =
      view |> element("#displacement-fleet-local-drill") |> render_click()

    {:ok, requests, _html} = live(conn, to)
    assert has_element?(requests, "#filter-chip-backend-fleet-local", "Backend: fleet-local")
    assert has_element?(requests, "#requests-table tbody tr")
  end
end
