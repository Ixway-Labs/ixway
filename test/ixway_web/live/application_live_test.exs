defmodule IxwayWeb.ApplicationLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias Ixway.Execution
  alias Ixway.Execution.{Annotations, App, Credential, OTLP, Project, Store}
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo
  alias IxwayWeb.GridHelpers

  @trace_id Base.decode16!("4bf92f3577b34da6a3ce929d0e0e4736", case: :lower)
  @span_id Base.decode16!("00f067aa0ba902b7", case: :lower)

  setup :register_and_log_in_user

  setup do
    project = Repo.get!(Project, Project.default_id())
    span = fixture_span()
    :ok = Store.persist_batch([%{project: project, spans: [span]}])

    {:ok, :created} =
      Annotations.record_outcome(project, %{
        "trace_id" => Base.encode16(@trace_id, case: :lower),
        "name" => "task_passed",
        "value" => true,
        "eligible" => true,
        "source_kind" => "deterministic",
        "rubric_name" => "fixture",
        "rubric_version" => "1",
        "idempotency_key" => "fixture-outcome"
      })

    %{project: project}
  end

  test "catalog, explorer, and detail render one project-scoped execution", %{conn: conn} do
    {:ok, other} =
      Execution.create_project(%{
        slug: "other-#{System.unique_integer([:positive])}",
        name: "Other"
      })

    other_span =
      fixture_span()
      |> Map.put(:trace_id, :crypto.strong_rand_bytes(16))
      |> Map.put(:application_name, "secret-other-project-app")
      |> Map.put(:resource, %{"service.name" => "secret-other-project-app"})

    :ok = Store.persist_batch([%{project: other, spans: [other_span]}])

    {:ok, catalog, html} = live(conn, ~p"/applications")
    assert html =~ "fixture-agent"
    refute html =~ "secret-other-project-app"
    assert has_element?(catalog, "#application-catalog")

    {:ok, other_catalog, other_html} = live(conn, ~p"/applications?project=#{other.id}")
    assert other_html =~ "secret-other-project-app"
    refute other_html =~ "fixture-agent"
    assert has_element?(other_catalog, "#application-project-picker")

    app_id =
      Repo.one!(
        from a in Ixway.Execution.App, where: a.project_id == ^Project.default_id(), select: a.id
      )

    # The catalog row is the application's anchor and the row navigates.
    app_href = "/applications/#{app_id}/runs?project=#{Project.default_id()}&via=applications"
    app_row = ".masu-row:has(#application-catalog-row-#{app_id})"
    assert has_element?(catalog, ~s(#{app_row} a[href="#{app_href}"]))
    assert has_element?(catalog, ~s(#{app_row} a[data-row-link][href="#{app_href}"]))
    refute has_element?(catalog, "#{app_row}[phx-click]")

    # Every catalog column that can order does, and a click marks the active one.
    view = catalog

    for field <- ~w(name runs sampled successes cost_usd last_run_at) do
      assert has_element?(
               view,
               "#application-catalog [role=columnheader][data-key=#{field}].masu-sortable"
             )
    end

    Masu.Test.sort(view, GridHelpers.grid_id(view, "application-catalog"), {"runs", :desc})
    assert sorts(view, "application-catalog") == [%{"key" => "runs", "dir" => "desc"}]

    # Two calls of one tool in one run is a retry finding — a *direct*
    # finding, which names its run; the path-level efficiency findings do
    # not, and render without a link.
    retries =
      for {span_id, offset} <- [{"00f067aa0ba902c1", 0}, {"00f067aa0ba902c2", 1}] do
        fixture_span()
        |> Map.merge(%{
          span_id: Base.decode16!(span_id, case: :lower),
          parent_span_id: @span_id,
          name: "search",
          kind: "tool",
          attributes: %{"ixway.tool.name" => "search"},
          started_at: DateTime.add(DateTime.utc_now(), offset, :second)
        })
      end

    :ok =
      Store.persist_batch([%{project: Repo.get!(Project, Project.default_id()), spans: retries}])

    {:ok, runs, html} = live(conn, ~p"/applications/#{app_id}/runs")
    assert html =~ "answer-ticket"
    assert_no_page_diff(runs)

    # An org-wide reader with content access keeps the repository dimension.
    {:ok, filtered, filtered_html} =
      live(conn, ~p"/applications/#{app_id}/runs?work_repository=acme%2Fapp")

    refute render(filtered) <> filtered_html =~ ~s(id="filter-ignored-work_repository")
    assert has_element?(runs, "#application-runs")

    for field <- ~w(run workflow release spans requests outcomes elapsed cost_usd) do
      assert has_element?(
               runs,
               "#application-runs [role=columnheader][data-key=#{field}].masu-sortable"
             )
    end

    Masu.Test.sort(runs, GridHelpers.grid_id(runs, "application-runs"), {"spans", :desc})
    assert sorts(runs, "application-runs") == [%{"key" => "spans", "dir" => "desc"}]

    # Each run row anchors to its page and navigates as a whole; a direct
    # finding names its run and links there.
    trace_hex = Base.encode16(@trace_id, case: :lower)

    run_href =
      "/applications/#{app_id}/runs/#{trace_hex}?project=#{Project.default_id()}&via=applications"

    assert has_element?(runs, ~s(#{run_row(trace_hex)} a[href="#{run_href}"]))
    assert has_element?(runs, ~s(#{run_row(trace_hex)} a[data-row-link][href="#{run_href}"]))
    refute has_element?(runs, "#{run_row(trace_hex)}[phx-click]")
    assert has_element?(runs, ~s(#workflow-findings a[href="#{run_href}"]), "retry")

    assert has_element?(runs, ~s|#workflow-findings [id$="-drill"]:not([href])|),
           "an efficiency finding has no run to open and must say so with an inert cell"

    assert has_element?(runs, "#release-comparison")
    assert has_element?(runs, "#workflow-map")
    assert has_element?(runs, "#workflow-comparisons")
    assert has_element?(runs, "#workflow-findings")
    assert has_element?(runs, "#application-debt-candidates")
    assert html =~ "fixture@1"

    # Following a run row ends the runs view, so it goes last.
    {:error, {:live_redirect, %{to: ^run_href}}} =
      runs |> element("#{run_row(trace_hex)} a[data-row-link]") |> render_click()

    trace_id = Base.encode16(@trace_id, case: :lower)
    {:ok, detail, html} = live(conn, ~p"/applications/#{app_id}/runs/#{trace_id}")
    assert html =~ "task_passed"
    assert_no_page_diff(detail)

    # A run lights the Agents entry, whose group holds Applications, and,
    # being a detail page, renders no tab strip of its own.
    assert has_element?(
             detail,
             ~s(#nav-sidebar a[href="/agents/composition"].menu-active)
           )

    refute has_element?(detail, "#page-tabs")

    # The way back is the origin: applications by default, the drill's
    # `via` when one arrived — and the application itself stays a link.
    assert has_element?(detail, ~s(#scope-via[href="/applications"]), "Applications")
    assert has_element?(detail, ~s(#run-application[href="#{app_href}"]))

    {:ok, drilled, _html} =
      live(conn, ~p"/applications/#{app_id}/runs/#{trace_id}?via=insights")

    assert has_element?(drilled, ~s(#scope-via[href="/insights"]), "Purpose")
    assert html =~ "No gateway requests correlated"
    assert has_element?(detail, "#execution-waterfall")

    assert has_element?(
             detail,
             ".ix-panel:has(#execution-waterfall) ~ #run-detail-panels #run-time-decomposition"
           )
  end

  # ADR-0064 §2.4 (P3-A): the runs page reads its scope from the URL; a
  # comparison row and a path card are same-page re-filters.
  describe "the runs page's filter" do
    setup %{project: project} do
      other_release =
        fixture_span()
        |> Map.put(:trace_id, :crypto.strong_rand_bytes(16))
        |> Map.put(:span_id, :crypto.strong_rand_bytes(8))
        |> Map.merge(%{
          release: "v3",
          workflow_version: "3",
          cohort: "beta",
          resource: %{"service.name" => "fixture-agent", "service.version" => "v3"}
        })

      :ok = Store.persist_batch([%{project: project, spans: [other_release]}])

      app_id =
        Repo.one!(from a in App, where: a.project_id == ^project.id, select: a.id)

      %{
        app_id: app_id,
        trace_hex: Base.encode16(@trace_id, case: :lower),
        other_hex: Base.encode16(other_release.trace_id, case: :lower)
      }
    end

    test "a URL filter narrows the runs, the tables and the map, with a chip", %{
      conn: conn,
      app_id: app_id,
      trace_hex: trace_hex,
      other_hex: other_hex
    } do
      {:ok, runs, _html} = live(conn, ~p"/applications/#{app_id}/runs?release=v2")

      assert has_element?(runs, "#filter-chip-release-v2", "Release: v2")
      assert has_element?(runs, run_row(trace_hex))
      refute has_element?(runs, run_row(other_hex))
      refute has_element?(runs, "#release-comparison .masu-body .masu-row", "v3")

      # The old GET params keep resolving as filters.
      {:ok, old, _html} =
        live(conn, ~p"/applications/#{app_id}/runs?environment=test&release=v3")

      assert has_element?(old, "#filter-chip-environment-test")
      assert has_element?(old, run_row(other_hex))
      refute has_element?(old, run_row(trace_hex))
    end

    test "a comparison row and a path card re-filter the page in place", %{
      conn: conn,
      app_id: app_id,
      project: project,
      trace_hex: trace_hex,
      other_hex: other_hex
    } do
      {:ok, runs, _html} = live(conn, ~p"/applications/#{app_id}/runs")
      assert has_element?(runs, run_row(trace_hex))
      assert has_element?(runs, run_row(other_hex))

      href =
        "/applications/#{app_id}/runs?project=#{project.id}&via=applications&workflow_version=3"

      version_row = ".masu-row:has(#workflow-version-comparison-row-3-none)"
      assert has_element?(runs, ~s(#{version_row} a[data-row-link][href="#{href}"]))

      runs |> element("#{version_row} a[data-row-link]") |> render_click()
      assert_patch(runs, href)
      assert has_element?(runs, "#filter-chip-workflow_version-3", "Workflow version: 3")
      assert has_element?(runs, run_row(other_hex))
      refute has_element?(runs, run_row(trace_hex))

      # A path card narrows to its fingerprint, on top of the version.
      [path_link] =
        runs
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(a[id^="workflow-path-"][id$="-runs"]))
        |> Enum.map(&(LazyHTML.attribute(&1, "href") |> List.first()))

      assert path_link =~
               ~r{^/applications/#{app_id}/runs\?project=.*&path=[0-9a-f]+&workflow_version=3$}

      runs |> element(~s(a[id^="workflow-path-"][id$="-runs"])) |> render_click()
      assert has_element?(runs, ~s([id^="filter-chip-path-"]))
      assert has_element?(runs, run_row(other_hex))

      # Clear returns to the bare page with the project kept.
      runs |> element("#filter-clear") |> render_click()
      assert_patch(runs, "/applications/#{app_id}/runs?project=#{project.id}&via=applications")
      assert has_element?(runs, run_row(trace_hex))
    end

    test "outcome, node and experiment are dimensions; an unknown one is an ignored chip", %{
      conn: conn,
      app_id: app_id,
      trace_hex: trace_hex,
      other_hex: other_hex
    } do
      {:ok, runs, _html} = live(conn, ~p"/applications/#{app_id}/runs?outcome=task_passed")
      assert has_element?(runs, run_row(trace_hex))
      refute has_element?(runs, run_row(other_hex))

      {:ok, none, _html} = live(conn, ~p"/applications/#{app_id}/runs?not[outcome]=task_passed")
      refute has_element?(none, run_row(trace_hex))
      assert has_element?(none, run_row(other_hex))

      {:ok, node, _html} = live(conn, ~p"/applications/#{app_id}/runs?node=answer-ticket")
      assert has_element?(node, run_row(trace_hex))

      {:ok, ignored, _html} = live(conn, ~p"/applications/#{app_id}/runs?activity=fix")
      assert has_element?(ignored, "#filter-ignored-activity", "ignored activity=fix")
      assert has_element?(ignored, run_row(trace_hex))
      assert has_element?(ignored, run_row(other_hex))
    end

    # The list's window: none by default (the newest runs, whenever they
    # ran), the lists' presets, in the URL through the shared codec.
    test "with no window the list is the newest runs, as before", %{
      conn: conn,
      app_id: app_id,
      trace_hex: trace_hex,
      other_hex: other_hex
    } do
      age_run(other_hex, 3)
      {:ok, runs, _html} = live(conn, ~p"/applications/#{app_id}/runs")
      assert has_element?(runs, "p.page-scope", "newest 2 runs")
      refute has_element?(runs, "#filter-window-week[checked]")
      assert has_element?(runs, run_row(trace_hex))
      assert has_element?(runs, run_row(other_hex))

      for window <- ~w(hour day week month),
          do: assert(has_element?(runs, "#filter-window-#{window}"))
    end

    test "a preset writes the window to the URL and narrows the runs", %{
      conn: conn,
      app_id: app_id,
      trace_hex: trace_hex,
      other_hex: other_hex
    } do
      age_run(other_hex, 3)
      {:ok, runs, _html} = live(conn, ~p"/applications/#{app_id}/runs")

      runs
      |> element("#run-filters")
      |> render_change(%{"_target" => ["window"], "window" => "day"})

      assert assert_patch(runs) =~ "window=day"
      assert has_element?(runs, "p.page-scope", "24h · 1 run")
      assert has_element?(runs, "#filter-window-day[checked]")
      assert has_element?(runs, run_row(trace_hex))
      refute has_element?(runs, run_row(other_hex))
    end

    test "an unreadable window is an ignored chip and the list stays whole", %{
      conn: conn,
      app_id: app_id,
      trace_hex: trace_hex,
      other_hex: other_hex
    } do
      {:ok, runs, _html} = live(conn, ~p"/applications/#{app_id}/runs?window=fortnight")
      assert has_element?(runs, "#filter-ignored-window")
      assert has_element?(runs, "p.page-scope", "newest 2 runs")
      assert has_element?(runs, run_row(trace_hex))
      assert has_element?(runs, run_row(other_hex))
    end
  end

  # A mistyped URL used to raise `Ecto.Query.CastError` — a 500 — because
  # the id reached `Repo.get_by` uncast. It lands on the catalog with the
  # flash the mount always meant to give.
  describe "an application id that is not one" do
    @tag :regression
    test "the runs page flashes instead of raising", %{conn: conn, project: project} do
      assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
               live(conn, ~p"/applications/not-a-uuid/runs")

      assert to == "/applications?project=#{project.id}"
      assert flash["error"] == "No such application."
    end

    test "a run page under it flashes the application, not the run", %{
      conn: conn,
      project: project
    } do
      trace = Base.encode16(@trace_id, case: :lower)

      assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
               live(conn, ~p"/applications/not-a-uuid/runs/#{trace}")

      assert to == "/applications?project=#{project.id}"
      assert flash["error"] == "No such application."
    end

    test "a well-formed id with no application still flashes", %{conn: conn} do
      assert {:error, {:live_redirect, %{flash: flash}}} =
               live(conn, ~p"/applications/#{Ecto.UUID.generate()}/runs")

      assert flash["error"] == "No such application."
    end

    test "a real application with no such run says the run is missing", %{
      conn: conn,
      project: project
    } do
      app = Repo.one!(from a in App, where: a.project_id == ^project.id, limit: 1)

      assert {:error, {:live_redirect, %{flash: flash}}} =
               live(conn, ~p"/applications/#{app.id}/runs/#{String.duplicate("0", 32)}")

      assert flash["error"] == "No such run."
    end
  end

  test "Lemieux hierarchy, owned semantics, events, and time buckets are legible", %{
    conn: conn,
    project: project
  } do
    body = File.read!("test/support/fixtures/execution/lemieux_otlp.json")
    assert {:ok, spans, 0} = OTLP.decode("application/json", body)
    assert :ok = Store.persist_batch([%{project: project, spans: spans}])

    now = DateTime.utc_now()

    request =
      Repo.insert!(%RequestRecord{
        project_id: project.id,
        trace_id: Base.decode16!("22222222222222222222222222222222", case: :lower),
        caller_span_id: Base.decode16!("0000000000000010", case: :lower),
        requested_model: "fixture-model",
        resolved_model: "fixture-model",
        backend_id: "fixture-anthropic",
        status: "ok",
        requested_at: now,
        completed_at: DateTime.add(now, 1, :second),
        cost_usd: Decimal.new("0.01"),
        cost_provenance: "fixture",
        unpriced: false,
        idempotency_key: :crypto.hash(:sha256, "lemieux-live-request"),
        chain_id: "lemieux-live-#{System.unique_integer([:positive])}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "lemieux-live-row"),
        hash_version: 1,
        inserted_at: now
      })

    assert :ok = Store.correlate_gateway_row(request)

    app = Repo.get_by!(App, project_id: project.id, name: "fixture-agent-application")

    {:ok, detail, html} =
      live(conn, ~p"/applications/#{app.id}/runs/22222222222222222222222222222222")

    assert has_element?(detail, "#run-time-decomposition", "Agent")
    assert has_element?(detail, "#run-time-decomposition", "Harness")
    assert has_element?(detail, "#execution-waterfall", "lemieux provider wait")
    assert has_element?(detail, "#execution-waterfall", "lemieux/lemieux")
    assert has_element?(detail, "#execution-waterfall", "operation: turn")
    assert has_element?(detail, "#execution-waterfall", "role: subagent")
    assert has_element?(detail, "#execution-waterfall", "first delta: 800ms")
    assert has_element?(detail, "#run-gateway-requests", "lemieux turn (custom)")
    grid = GridHelpers.grid_id(detail, "run-gateway-requests")
    refute has_element?(detail, "#run-gateway-requests [role=columnheader]", "Method")
    Masu.Test.layout(detail, grid, hidden: [:session, :backend])
    assert [%{"method" => "Trace context"}] = Masu.Test.rows(detail, grid)
    assert html =~ "child of lemieux turn"

    # The correlated span opens its request; the correlation row points
    # back at the span on this page and opens the request.
    span_hex = "0000000000000010"

    assert has_element?(
             detail,
             ~s(#span-#{span_hex}-request[href="/requests/#{request.id}?via=applications"])
           )

    correlation = ".masu-row:has(#run-gateway-requests-row-#{request.id})"
    assert has_element?(detail, ~s(#{correlation} a[href="#span-#{span_hex}"]))

    assert has_element?(
             detail,
             ~s(#{correlation} a[data-row-link][href="/requests/#{request.id}?via=applications"])
           )
  end

  describe "telemetry credentials" do
    test "mints a scoped token, shows it once, and stores only its hash", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, ~p"/applications")

      html =
        view
        |> form("#mint-telemetry-credential-form",
          credential: %{name: "production-collector", scopes: ["traces"]}
        )
        |> render_submit()

      assert [token] = Regex.run(~r/ixt_[A-Za-z0-9_\-]+/, html)
      assert has_element?(view, "#minted-telemetry-token")

      assert has_element?(
               view,
               "#telemetry-credentials .masu-body .masu-row",
               "production-collector"
             )

      credential =
        Repo.get_by!(Credential,
          project_id: project.id,
          name: "production-collector"
        )

      assert credential.scopes == ["traces"]
      assert credential.token_hash == Keys.hash_token(token)
      refute to_string(credential.token_hash) == token
      assert {:ok, ^credential, ^project} = Execution.authenticate(token, "traces")
      assert Execution.authenticate(token, "annotations") == :error

      refute view |> element("#dismiss-telemetry-token") |> render_click() =~ token
      refute has_element?(view, "#minted-telemetry-token")
    end

    test "requires at least one scope", %{conn: conn, project: project} do
      {:ok, view, _html} = live(conn, ~p"/applications")

      html =
        render_submit(view, "mint_telemetry_credential", %{
          "credential" => %{"name" => "powerless", "scopes" => []}
        })

      assert html =~ "Choose at least one telemetry scope"

      refute Repo.exists?(
               from c in Credential,
                 where: c.project_id == ^project.id and c.name == "powerless"
             )
    end

    test "reports a duplicate name without replacing the existing credential", %{
      conn: conn,
      project: project
    } do
      {:ok, existing, _token} =
        Execution.create_credential(project.id, %{name: "already-minted"})

      {:ok, view, _html} = live(conn, ~p"/applications")

      html =
        view
        |> form("#mint-telemetry-credential-form",
          credential: %{name: "already-minted", scopes: ["traces"]}
        )
        |> render_submit()

      assert html =~ "Could not mint credential"

      assert [credential] =
               Repo.all(
                 from c in Credential,
                   where: c.project_id == ^project.id and c.name == "already-minted"
               )

      assert credential.id == existing.id
    end

    test "lists only the selected project's credentials", %{conn: conn} do
      {:ok, default_credential, _token} =
        Execution.create_credential(Project.default_id(), %{name: "default-collector"})

      {:ok, other} =
        Execution.create_project(%{
          slug: "credential-project-#{System.unique_integer([:positive])}",
          name: "Credential project"
        })

      {:ok, other_credential, _token} =
        Execution.create_credential(other.id, %{name: "other-collector"})

      {:ok, default_view, _html} = live(conn, ~p"/applications")
      assert has_element?(default_view, credential_row(default_credential.id))
      refute has_element?(default_view, credential_row(other_credential.id))

      {:ok, other_view, _html} = live(conn, ~p"/applications?project=#{other.id}")
      refute has_element?(other_view, credential_row(default_credential.id))
      assert has_element?(other_view, credential_row(other_credential.id))
    end

    test "revokes a credential without deleting its audit row", %{conn: conn, project: project} do
      {:ok, credential, token} =
        Execution.create_credential(project.id, %{name: "retired-collector"})

      {:ok, view, _html} = live(conn, ~p"/applications")

      view
      |> element("#revoke-telemetry-credential-#{credential.id}")
      |> render_click()

      assert Repo.get!(Credential, credential.id).status == "revoked"
      assert Execution.authenticate(token, "traces") == :error
      assert has_element?(view, credential_row(credential.id), "revoked")
      refute has_element?(view, "#revoke-telemetry-credential-#{credential.id}")
    end
  end

  defp fixture_span do
    started_at = DateTime.utc_now()

    %{
      trace_id: @trace_id,
      span_id: @span_id,
      parent_span_id: nil,
      name: "answer-ticket",
      kind: "workflow",
      otel_kind: 1,
      started_at: started_at,
      ended_at: DateTime.add(started_at, 2, :second),
      status_code: 1,
      status_message: nil,
      attributes: %{"ixway.workflow.name" => "answer-ticket"},
      resource: %{"service.name" => "fixture-agent", "service.version" => "v2"},
      application_name: "fixture-agent",
      service_namespace: "",
      environment: "test",
      release: "v2",
      workflow_name: "answer-ticket",
      workflow_version: "2",
      conversation_id: "ticket-42",
      scope_name: "fixture",
      scope_version: "1",
      schema_url: nil,
      links: [],
      dropped_attributes_count: 0,
      flags: 1,
      sampled: true,
      source: "sdk",
      observed_at: DateTime.utc_now()
    }
  end

  defp run_row(hex), do: "#application-runs .masu-row:has(#application-runs-row-#{hex})"

  defp age_run(hex, days) do
    trace_id = Base.decode16!(hex, case: :lower)
    at = DateTime.add(DateTime.utc_now(), -days, :day)

    Repo.update_all(from(t in Ixway.Execution.Trace, where: t.trace_id == ^trace_id),
      set: [started_at: at]
    )
  end

  defp credential_row(id),
    do: "#telemetry-credentials .masu-row:has(#telemetry-credentials-row-#{id})"

  defp sorts(view, outer_id) do
    [wire] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{outer_id} [data-masu]")
      |> LazyHTML.attribute("data-masu")

    Jason.decode!(wire)["query"]["sorts"]
  end
end
