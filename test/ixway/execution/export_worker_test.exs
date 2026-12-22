defmodule Ixway.Execution.ExportWorkerTest do
  use Ixway.DataCase, async: false

  import Plug.Conn

  alias Ixway.Execution.{ExportWorker, OTLP, Project, Span, Store}
  alias Ixway.Operator.{Secrets, Settings}

  defmodule Collector do
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      send(opts[:notify], {:otlp_export, conn.request_path, conn.req_headers, body})
      send_resp(conn, 200, "{}")
    end
  end

  test "a retained structural span round-trips through standard OTLP/HTTP JSON" do
    old = Application.get_env(:ixway, Ixway.Execution.Export)
    on_exit(fn -> restore_export(old) end)

    endpoint = start_collector()
    Application.put_env(:ixway, Ixway.Execution.Export, endpoint: endpoint)

    project = Repo.get!(Project, Project.default_id())
    :ok = Store.persist_batch([%{project: project, spans: [span()]}])
    stored = Repo.one!(Span)

    assert :ok = ExportWorker.perform(%Oban.Job{args: %{"span_id" => stored.id}})
    assert_receive {:otlp_export, "/v1/traces", headers, body}
    assert {"content-type", "application/json"} in headers
    assert {:ok, [exported], 0} = OTLP.decode("application/json", body)
    assert exported.trace_id == stored.trace_id
    assert exported.span_id == stored.span_id
    assert exported.application_name == "export-fixture"
    assert [event] = exported.events
    assert event.name == "lemieux.provider.first_delta"
    assert event.attributes["lemieux.duration_ms"] == 25
    assert event.dropped_attributes_count == 1
    refute inspect(body) =~ "content never exported"
    refute inspect(body) =~ "event content never exported"
    refute inspect(body) =~ "event-secret"
  end

  defmodule Redirector do
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      conn
      |> put_resp_header("location", opts[:to] <> conn.request_path)
      |> send_resp(307, "")
    end
  end

  describe "destination safety" do
    setup do
      old = Application.get_env(:ixway, Ixway.Execution.Export)

      on_exit(fn ->
        restore_export(old)
        Settings.reset("execution.export_bearer_secret")
      end)

      project = Repo.get!(Project, Project.default_id())
      :ok = Store.persist_batch([%{project: project, spans: [span()]}])
      %{stored: Repo.one!(Span)}
    end

    test "sends only an export-purpose secret as the bearer", %{stored: stored} do
      endpoint = start_collector()
      Application.put_env(:ixway, Ixway.Execution.Export, endpoint: endpoint)
      {:ok, _} = Secrets.put(%{name: "trace-bearer", purpose: "export", value: "export-token"})
      {:ok, _} = Settings.put("execution.export_bearer_secret", "trace-bearer")

      assert :ok = ExportWorker.perform(%Oban.Job{args: %{"span_id" => stored.id}})
      assert_receive {:otlp_export, _path, headers, _body}
      assert {"authorization", "Bearer export-token"} in headers
    end

    test "never sends a provider key named by the setting to the endpoint", %{stored: stored} do
      endpoint = start_collector()
      Application.put_env(:ixway, Ixway.Execution.Export, endpoint: endpoint)
      {:ok, _} = Secrets.put(%{name: "was-export", purpose: "export", value: "first"})
      {:ok, _} = Settings.put("execution.export_bearer_secret", "was-export")
      # The name now belongs to a provider credential (or was always one).
      {:ok, _} = Secrets.put(%{name: "was-export", purpose: "provider", value: "provider-key"})

      assert :ok = ExportWorker.perform(%Oban.Job{args: %{"span_id" => stored.id}})
      assert_receive {:otlp_export, _path, headers, _body}
      refute Enum.any?(headers, fn {_name, value} -> value =~ "provider-key" end)
      refute List.keymember?(headers, "authorization", 0)
    end

    test "does not follow a redirect to another host", %{stored: stored} do
      target = start_collector()

      pid =
        start_supervised!(
          {Bandit, plug: {Redirector, to: target}, scheme: :http, ip: :loopback, port: 0},
          id: make_ref()
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
      Application.put_env(:ixway, Ixway.Execution.Export, endpoint: "http://127.0.0.1:#{port}")

      assert {:error, message} = ExportWorker.perform(%Oban.Job{args: %{"span_id" => stored.id}})
      assert message =~ "307"
      refute_receive {:otlp_export, _path, _headers, _body}, 200
    end

    test "refuses a stored credential over plain http to a remote host, once", %{stored: stored} do
      # Saved while the endpoint was acceptable (the write path refuses the pair),
      # as an install from before the rule would hold it.
      Application.put_env(:ixway, Ixway.Execution.Export, endpoint: "http://127.0.0.1:9")
      {:ok, _} = Secrets.put(%{name: "trace-bearer", purpose: "export", value: "vault-token"})
      {:ok, _} = Settings.put("execution.export_bearer_secret", "trace-bearer")
      Application.put_env(:ixway, Ixway.Execution.Export, endpoint: "http://collector.invalid")

      # Deterministic: cancelled, not retried ten times.
      assert {:cancel, message} = ExportWorker.perform(%Oban.Job{args: %{"span_id" => stored.id}})
      assert message =~ "plain http"
      refute message =~ "vault-token"
    end

    test "the deployment's own token still goes to its plain-http collector", %{stored: stored} do
      Application.put_env(:ixway, Ixway.Execution.Export,
        endpoint: "http://collector.invalid",
        headers: [{"authorization", "Bearer boot-token"}]
      )

      # Attempted (and failing to resolve here), not refused.
      assert {:error, %Req.TransportError{}} =
               ExportWorker.perform(%Oban.Job{args: %{"span_id" => stored.id}})
    end

    test "the deployment's token is not sent to an endpoint changed in settings", %{
      stored: stored
    } do
      endpoint = start_collector()

      Application.put_env(:ixway, Ixway.Execution.Export,
        endpoint: "http://deployment-collector.invalid",
        headers: [{"authorization", "Bearer boot-token"}, {"x-tenant", "t1"}]
      )

      on_exit(fn -> Settings.reset("execution.export_endpoint") end)
      {:ok, _} = Settings.put("execution.export_endpoint", endpoint)

      assert :ok = ExportWorker.perform(%Oban.Job{args: %{"span_id" => stored.id}})
      assert_receive {:otlp_export, _path, headers, _body}
      refute List.keymember?(headers, "authorization", 0)
      assert {"x-tenant", "t1"} in headers
    end
  end

  defp start_collector do
    pid =
      start_supervised!(
        {Bandit, plug: {Collector, notify: self()}, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  defp span do
    now = DateTime.utc_now()

    %{
      trace_id: :crypto.strong_rand_bytes(16),
      span_id: :crypto.strong_rand_bytes(8),
      parent_span_id: nil,
      name: "export-run",
      kind: "workflow",
      otel_kind: 1,
      started_at: now,
      ended_at: DateTime.add(now, 1, :second),
      status_code: 1,
      status_message: nil,
      attributes: %{
        "ixway.span.kind" => "workflow",
        "gen_ai.input.messages" => "content never exported"
      },
      resource: %{"service.name" => "export-fixture"},
      application_name: "export-fixture",
      service_namespace: "",
      environment: "test",
      release: "1",
      workflow_name: "export-run",
      workflow_version: "1",
      conversation_id: nil,
      scope_name: "fixture",
      scope_version: "1",
      schema_url: "https://opentelemetry.io/schemas/1.42.0",
      links: [],
      events: [
        %{
          event_index: 0,
          name: "lemieux.provider.first_delta",
          occurred_at: DateTime.add(now, 25, :millisecond),
          attributes: %{
            "lemieux.duration_ms" => 25,
            "exception.message" => "event content never exported",
            "authorization" => "Bearer event-secret"
          },
          dropped_attributes_count: 1
        }
      ],
      dropped_attributes_count: 0,
      dropped_events_count: 0,
      flags: 1,
      sampled: true,
      source: "sdk",
      observed_at: now
    }
  end

  defp restore_export(nil), do: Application.delete_env(:ixway, Ixway.Execution.Export)
  defp restore_export(value), do: Application.put_env(:ixway, Ixway.Execution.Export, value)
end
