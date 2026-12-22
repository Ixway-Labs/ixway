defmodule Ixway.Demo.ShowcaseTest do
  use Ixway.DataCase, async: false
  alias Ixway.Demo.{Personas, Replay, Safety, Seed, Showcase, Topology}
  alias Ixway.Operator.{GatewayConfig, Settings}
  alias IxwayWeb.Endpoint
  alias IxwayWeb.Plugs.DemoGuard

  alias Ixway.Accounts.Admission
  alias Ixway.Commands
  alias Ixway.DemoRuntime
  alias Ixway.Efficiency
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Keys
  alias Ixway.Gateway.Registry
  alias Ixway.Observe.Overview
  alias Ixway.Operator.SettingsCache

  setup do
    previous_topology = :ets.lookup(SettingsCache.table(), "gateway.topology")
    SettingsCache.delete("gateway.topology")
    DemoRuntime.setup()

    on_exit(fn ->
      SettingsCache.delete("gateway.topology")
      Enum.each(previous_topology, &:ets.insert(SettingsCache.table(), &1))
      Registry.reload()
    end)

    path =
      Path.join(System.tmp_dir!(), "showcase-test-#{System.unique_integer([:positive])}.json")

    Application.put_env(:ixway, :demo_credentials_path, path)

    on_exit(fn ->
      File.rm(path)
      Application.delete_env(:ixway, :demo_credentials_path)
    end)

    :ok
  end

  test "topology uses normal canonicalization and admits only the inert snapshot" do
    assert {:ok, %{document: document, runtime: runtime}} = Topology.validated()
    assert {:ok, ^document} = GatewayConfig.validate(document)
    assert Topology.safe_runtime?(runtime)
    assert length(runtime[:backends]) == 3

    assert Enum.all?(runtime[:backends], fn backend ->
             backend.lifecycle == :disabled and backend.auth == :none and
               backend.credentials == [] and
               backend.base_url == "http://127.0.0.1:9/v1" and backend.telemetry == nil and
               backend.supports_count_tokens == false
           end)

    [first | rest] = runtime[:backends]

    for changed <- [
          %{first | lifecycle: :ready},
          %{first | base_url: "http://localhost:9/v1"},
          %{first | auth: :provider},
          %{first | supports_count_tokens: true}
        ] do
      refute Topology.safe_runtime?(Keyword.put(runtime, :backends, [changed | rest]))
    end

    refute Topology.installed?()
    refute Topology.running_safe?()
  end

  test "endpoint configuration is loopback only and uses a fresh signing secret" do
    assert {:ok, first} = Showcase.configuration(4018)
    assert {:ok, second} = Showcase.configuration(4018)
    assert Showcase.safe_endpoint?(first)
    assert first[:secret_key_base] != second[:secret_key_base]
    refute Showcase.safe_endpoint?(Keyword.put(first, :http, ip: {0, 0, 0, 0}, port: 4018))
    refute Showcase.safe_endpoint?(Keyword.put(first, :check_origin, false))
    refute Showcase.safe_endpoint?(Keyword.put(first, :code_reloader, true))
    assert {:error, :invalid_showcase_port} = Showcase.configuration(0)
    assert {:error, :invalid_showcase_port} = Showcase.configuration("4018")
    assert {:error, :invalid_showcase_port} = Showcase.start(%{}, 80)
  end

  test "read-only HTTP boundary retains ordinary login/logout and refuses machine ingress" do
    original = Application.get_env(:ixway, :demo_runtime)
    Application.put_env(:ixway, :demo_runtime, Map.put(original, :read_only, true))

    for {method, path} <- [
          {"POST", "/v1/messages"},
          {"GET", "/V1/models"},
          {"POST", "/mcp"},
          {"POST", "/api/keys"},
          {"GET", "/internal/management/v1/status"},
          {"GET", "/auth/oidc"},
          {"GET", "/auth/oidc/callback"},
          {"GET", "/auth//oidc/callback"},
          {"GET", "/extensions"},
          {"GET", "/extensions/billing"},
          {"POST", "/settings"},
          {"PUT", "/users/settings"},
          {"POST", "/users/register"}
        ] do
      conn = DemoGuard.call(Plug.Test.conn(method, path), [])
      assert conn.halted
      assert conn.status == 403
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "demo_read_only"
    end

    # The HTTP server keeps `//auth/oidc` as the request path while the router
    # routes its split `path_info` (empty segments dropped) to `/auth/oidc`.
    # Plug.Test would read the `//` as a URI authority, so build what Bandit does.
    for {method, raw, segments} <- [
          {"GET", "//auth/oidc", ["auth", "oidc"]},
          {"GET", "//extensions/billing", ["extensions", "billing"]},
          {"POST", "//v1/messages", ["v1", "messages"]}
        ] do
      conn = %{Plug.Test.conn(method, "/") | request_path: raw, path_info: segments}
      assert DemoGuard.call(conn, []).halted, raw
    end

    for {method, path} <- [
          {"GET", "/"},
          {"GET", "/settings"},
          {"GET", "/live/websocket"},
          {"POST", "/users/log-in"},
          {"DELETE", "/users/log-out"}
        ] do
      refute DemoGuard.call(Plug.Test.conn(method, path), []).halted
    end

    Application.put_env(:ixway, :demo_runtime, original)
    refute DemoGuard.call(Plug.Test.conn("POST", "/v1/messages"), []).halted
  end

  test "serving preflight fills a fresh overview cache from replayed ledger rows" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-v2-showcase-overview-test",
        anchored_at: DateTime.utc_now() |> DateTime.truncate(:second),
        specification: %{
          "days" => 14,
          "cycles" => 2,
          "profile" => "showcase",
          "extraction" => "fixture-v2"
        }
      )

    assert {:error, :showcase_not_prepared} = Showcase.prepare_overview(context)
    assert {:ok, replay} = Replay.run(context, session_limit: 1)
    assert {:ok, _} = Topology.install(context)

    # Reproduce the offline profile's actual restart behavior, rather than
    # manually seeding the cache or asserting on ingest notifications.
    refute Application.get_env(:ixway, :warm_caches)
    assert :ok = Supervisor.terminate_child(Ixway.Supervisor, Overview)
    assert {:ok, _pid} = Supervisor.restart_child(Ixway.Supervisor, Overview)
    assert is_nil(Overview.snapshot(:month).summary.requests)

    endpoint_before = Application.get_env(:ixway, Endpoint)
    assert :ok = Showcase.prepare_overview(context)
    assert Overview.snapshot(:month).summary.requests == replay.requests
    assert Overview.snapshot(:month).summary.unpriced == replay.requests
    assert Application.get_env(:ixway, Endpoint) == endpoint_before
    refute endpoint_before[:server]
    assert :ok = Showcase.prepare_overview(context)
    assert Overview.snapshot(:month).summary.requests == replay.requests
  end

  test "owner installs exact topology and read-only commands cannot mutate accounts keys settings or scans" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-v2-showcase-test",
        anchored_at: DateTime.utc_now() |> DateTime.truncate(:second),
        specification: %{
          "days" => 14,
          "cycles" => 2,
          "profile" => "showcase",
          "extraction" => "fixture-v2"
        }
      )

    {:ok, roster} = Seed.roster(context)
    assert {:ok, _prepared} = Personas.run(context, roster)
    assert {:ok, report} = Topology.install(context)
    assert report.enabled_deployments == 0
    assert Topology.installed?()
    assert Topology.running_safe?()
    assert {:ok, ^report} = Topology.install(context)
    assert :ok = Safety.validate_context(context, phase: :serve)

    assert :ok =
             Personas.with_session(context, :owner, fn caller ->
               runtime = Application.get_env(:ixway, :demo_runtime)
               Application.put_env(:ixway, :demo_runtime, Map.put(runtime, :read_only, true))

               try do
                 refute Commands.writable?()

                 assert {:error, _} =
                          Admission.invite(
                            caller,
                            %{email: "extra@larkspur.example", role: "member"}
                          )

                 assert {:error, _} =
                          Keys.create_key(
                            caller,
                            %{name: "extra", project_id: Project.default_id()}
                          )

                 assert {:error, _} =
                          Settings.put_checked(
                            caller,
                            "gateway.topology",
                            %{},
                            Settings.revision("gateway.topology"),
                            "demo-test"
                          )

                 assert {:error, _} =
                          Efficiency.enqueue(caller, Project.default_id())

                 assert Topology.installed?()
                 :ok
               after
                 Application.put_env(:ixway, :demo_runtime, runtime)
               end
             end)
  end
end
