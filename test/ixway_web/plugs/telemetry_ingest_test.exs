defmodule IxwayWeb.Plugs.TelemetryIngestTest do
  use Ixway.DataCase, async: false

  import Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias Ixway.Execution
  alias Ixway.Execution.{Ingest, IngestConflict, Project, Span, SpanContent, Trace}
  alias IxwayWeb.Plugs.TelemetryIngest

  @trace "4bf92f3577b34da6a3ce929d0e0e4736"
  @root "00f067aa0ba902b7"
  @child "b7ad6b7169203331"
  @start 1_787_424_000_000_000_000

  setup do
    project = Repo.get!(Project, Project.default_id())

    {:ok, _credential, token} =
      Execution.create_credential(project.id, %{
        name: "test-#{System.unique_integer([:positive])}"
      })

    %{project: project, token: token}
  end

  test "accepts out-of-order spans, ignores duplicates, and exposes conflicts", %{token: token} do
    assert post_trace(token, payload([span(@child, @root, "tool")])).status == 200
    assert :ok = Ingest.sync()
    assert Repo.aggregate(Span, :count) == 1

    assert post_trace(token, payload([span(@root, nil, "workflow")])).status == 200
    assert post_trace(token, payload([span(@child, @root, "tool")])).status == 200
    assert :ok = Ingest.sync()

    assert Repo.aggregate(Span, :count) == 2

    assert Repo.one!(from t in Trace, where: t.trace_id == ^Base.decode16!(@trace, case: :lower)).span_count ==
             2

    trace = Repo.one!(from t in Trace, where: t.trace_id == ^Base.decode16!(@trace, case: :lower))
    assert trace.name == "workflow"
    assert trace.root_span_id == Base.decode16!(@root, case: :lower)

    changed = span(@child, @root, "tool-changed")
    assert post_trace(token, payload([changed])).status == 200
    assert :ok = Ingest.sync()

    assert Repo.aggregate(Span, :count) == 2
    assert Repo.aggregate(IngestConflict, :count) == 1
  end

  test "metadata-only retention keeps structure but no content or secrets", %{token: token} do
    body =
      span(@root, nil, "workflow")
      |> Map.update!("attributes", fn attributes ->
        attributes ++
          [
            kv("gen_ai.input.messages", %{"stringValue" => "sensitive prompt"}),
            kv("authorization", %{"stringValue" => "Bearer secret"})
          ]
      end)
      |> then(&payload([&1]))

    assert post_trace(token, body).status == 200
    assert :ok = Ingest.sync()

    stored = Repo.one!(Span)
    refute Map.has_key?(stored.attributes, "gen_ai.input.messages")
    refute Map.has_key?(stored.attributes, "authorization")
    assert stored.attributes["ixway.content_fingerprints"]["gen_ai.input.messages"]["bytes"] > 0
    assert stored.content_state == "redacted"
    assert Repo.aggregate(SpanContent, :count) == 0

    changed = String.replace(body, "sensitive prompt", "different prompt")
    assert post_trace(token, changed).status == 200
    assert Repo.aggregate(IngestConflict, :count) == 1
  end

  test "does not persist the telemetry credential inside status or error metadata", %{
    token: token
  } do
    body =
      @root
      |> span(nil, "failed-workflow")
      |> Map.put("status", %{
        "code" => 2,
        "message" => "authorization: Bearer #{token}"
      })
      |> Map.update!("attributes", fn attributes ->
        attributes ++ [kv("error.detail", %{"stringValue" => "x-api-key=#{token}"})]
      end)
      |> then(&payload([&1]))

    assert post_trace(token, body).status == 200
    assert :ok = Ingest.sync()

    stored = Repo.one!(Span)
    rendered = inspect(%{status_message: stored.status_message, attributes: stored.attributes})

    refute rendered =~ token
    assert stored.status_message =~ "[REDACTED]"
    assert stored.attributes["error.detail"] =~ "[REDACTED]"
  end

  test "auth, content type, and project limits fail before queueing", %{
    project: project,
    token: token
  } do
    assert post_trace("wrong", payload([])).status == 401

    # The Bearer scheme is case-insensitive: each reaches the content-type check.
    for scheme <- ["Bearer ", "bearer ", "BEARER "] do
      assert conn(:post, "/v1/traces", "bad")
             |> put_req_header("authorization", scheme <> token)
             |> put_req_header("content-type", "text/plain")
             |> TelemetryIngest.call([])
             |> Map.fetch!(:status) == 415
    end

    Repo.update_all(from(p in Project, where: p.id == ^project.id), set: [max_spans_per_batch: 1])
    limited = Repo.get!(Project, project.id)
    # Authentication reloads the changed project policy from Postgres.
    assert limited.max_spans_per_batch == 1

    assert post_trace(token, payload([span(@root, nil, "one"), span(@child, @root, "two")])).status ==
             413
  end

  test "accepts gzip but bounds decompressed bytes", %{project: project, token: token} do
    body = payload([span(@root, nil, "compressed")])

    response =
      conn(:post, "/v1/traces", :zlib.gzip(body))
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("content-encoding", "gzip")
      |> TelemetryIngest.call([])

    assert response.status == 200
    assert Repo.aggregate(Span, :count) == 1

    Repo.update_all(from(p in Project, where: p.id == ^project.id), set: [max_batch_bytes: 512])
    oversized = String.replace(body, "compressed", String.duplicate("a", 2_000))
    assert byte_size(:zlib.gzip(oversized)) < 512

    refused =
      conn(:post, "/v1/traces", :zlib.gzip(oversized))
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("content-encoding", "gzip")
      |> TelemetryIngest.call([])

    assert refused.status == 413
  end

  defp post_trace(token, body) do
    conn(:post, "/v1/traces", body)
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> TelemetryIngest.call([])
  end

  defp payload(spans) do
    Jason.encode!(%{
      "resourceSpans" => [
        %{
          "resource" => %{
            "attributes" => [kv("service.name", %{"stringValue" => "fixture-app"})]
          },
          "scopeSpans" => [%{"scope" => %{"name" => "fixture"}, "spans" => spans}]
        }
      ]
    })
  end

  defp span(id, parent, name) do
    %{
      "traceId" => @trace,
      "spanId" => id,
      "parentSpanId" => parent,
      "name" => name,
      "kind" => 1,
      "startTimeUnixNano" => Integer.to_string(@start),
      "endTimeUnixNano" => Integer.to_string(@start + 1_000_000),
      "flags" => 1,
      "attributes" => [kv("ixway.span.kind", %{"stringValue" => name})]
    }
  end

  defp kv(key, value), do: %{"key" => key, "value" => value}
end
