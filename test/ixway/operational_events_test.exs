defmodule Ixway.OperationalEventsTest do
  use ExUnit.Case, async: false

  alias Ixway.Observe.Envelope
  alias Ixway.OperationalEvents

  @secret "person@example.com /users/log-in/private-token\r\n"
  @boot "363c9525-cb67-41fc-8e0c-a545cd0bf493"

  setup do
    owner = self()

    plug = fn conn, _opts ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(owner, {:collector, self(), conn.method, conn.request_path, body})

      receive do
        {:reply, status, body} ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(status, body)
      end
    end

    server = start_supervised!({Bandit, plug: plug, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    exporter =
      start_supervised!(
        {OperationalEvents,
         endpoint: "http://127.0.0.1:#{port}/v1/logs", interval_ms: 60_000, boot: @boot}
      )

    %{exporter: exporter}
  end

  test "only bounded telemetry fields reach the collector", %{exporter: exporter} do
    envelope = %Envelope{
      ingress_dialect: :responses,
      method: "POST",
      path: @secret,
      requested_at: DateTime.utc_now(),
      status: :upstream_error,
      interrupted: true,
      requested_model: @secret,
      request_headers: [{"authorization", @secret}],
      request_body: @secret,
      response_body: @secret
    }

    record([:ixway, :gateway, :request, :settled], %{envelope: envelope})

    for number <- 1..200 do
      record([:ixway, :gateway, :refused], %{reason: @secret <> to_string(number)})
    end

    record([:ixway, :repo, :query], %{
      result: {:error, %{message: @secret}},
      params: [{:user, @secret}],
      query: @secret
    })

    record([:oban, :job, :exception], %{
      job: %Oban.Job{worker: @secret, args: %{"secret" => @secret}},
      error: %{url: @secret}
    })

    {body, logs} = flush(exporter, 200, "{}")

    for marker <- ["person@example.com", "/users/log-in/", "private-token"] do
      refute body =~ marker
    end

    for {code, severity} <- [
          {"runtime.observer_started", 9},
          {"database.query_failed", 17},
          {"gateway.upstream_interrupted", 13},
          {"worker.failed", 17}
        ] do
      assert Enum.any?(logs, &(&1["eventName"] == code and &1["severityNumber"] == severity))
    end

    assert [refusal] = Enum.filter(logs, &(&1["eventName"] == "gateway.refused"))
    assert attributes(refusal)["ixway.category"] == %{"stringValue" => "other"}
    assert attributes(refusal)["ixway.count"] == %{"intValue" => "200"}
    assert %{observations: observed, lost_records: 0} = OperationalEvents.status()
    assert observed >= 204
  end

  test "failed and partially rejected batches report loss without replay", %{exporter: exporter} do
    {_body, first} = flush(exporter, 503, ~s({"error":"#{@secret}"}))
    count = length(first)

    assert %{sent_records: 0, lost_records: ^count, failed_exports: 1} =
             OperationalEvents.status()

    :telemetry.execute([:ixway, :gateway, :shed], %{}, %{reason: :observe_backlog})

    {_body, second} =
      flush(
        exporter,
        200,
        ~s({"partialSuccess":{"rejectedLogRecords":"1","errorMessage":"capacity"}})
      )

    refute Enum.any?(second, &(&1["eventName"] == "runtime.observer_started"))
    assert [coverage] = Enum.filter(second, &(&1["eventName"] == "runtime.coverage"))
    assert attributes(coverage)["ixway.lost_records"] == %{"intValue" => to_string(count)}

    assert %{lost_records: lost, sent_records: sent, failed_exports: 1} =
             OperationalEvents.status()

    assert lost == count + 1
    assert sent == length(second) - 1
  end

  # Exercise the registered handler while keeping the deliberately malformed
  # payloads away from the application's other telemetry subscribers.
  defp record(event, metadata) do
    handler = Enum.find(:telemetry.list_handlers(event), &(&1.id == OperationalEvents))
    handler.function.(event, %{}, metadata, handler.config)
  end

  defp flush(exporter, status, reply) do
    send(exporter, :flush)
    assert_receive {:collector, connection, "POST", "/v1/logs", body}, 3_000
    send(connection, {:reply, status, reply})

    assert %{"resourceLogs" => [resource]} = Jason.decode!(body)
    assert attributes(resource["resource"])["service.instance.id"] == %{"stringValue" => @boot}
    assert [%{"scope" => %{"version" => "1"}, "logRecords" => records}] = resource["scopeLogs"]
    {body, records}
  end

  defp attributes(%{"attributes" => attrs}),
    do: Map.new(attrs, &{&1["key"], &1["value"]})
end
