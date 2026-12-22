defmodule Ixway.Execution.RetentionAuditTest do
  use Ixway.DataCase, async: true

  import Ecto.Query

  alias Ixway.Execution

  alias Ixway.Execution.{
    Audit,
    Project,
    Retention,
    Span,
    SpanContent,
    SpanEvent,
    SpanEventContent,
    Store,
    Trace
  }

  test "time-boxed content is purged while structural telemetry remains" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "retention-#{System.unique_integer([:positive])}",
        name: "Retention fixture",
        content_tier: "time_boxed",
        content_days: 1
      })

    :ok = Store.persist_batch([%{project: project, spans: [span("retained prompt")]}])
    stored = Repo.one!(from s in Span, where: s.project_id == ^project.id)
    assert stored.content_state == "retained"
    assert Repo.aggregate(SpanContent, :count) == 1

    past = DateTime.add(DateTime.utc_now(), -1, :second)
    Repo.update_all(SpanContent, set: [purge_after: past])

    assert Retention.purge_expired(DateTime.utc_now(), batch_size: 1) == 1
    assert Repo.aggregate(SpanContent, :count) == 0
    assert Repo.reload!(stored).content_state == "purged"
    assert Repo.aggregate(Span, :count) == 1
  end

  test "execution audit checks the live mixed-source invariants" do
    project = Repo.get!(Project, Project.default_id())
    :ok = Store.persist_batch([%{project: project, spans: [span("prompt")]}])
    assert Audit.findings() == []

    Repo.update_all(from(t in Trace, where: t.project_id == ^project.id), set: [span_count: 2])

    assert Enum.any?(Audit.findings(), &String.contains?(&1, "but 1 are durable"))

    Repo.update_all(
      from(t in Trace, where: t.project_id == ^project.id),
      set: [path_fingerprint: :crypto.strong_rand_bytes(32)]
    )

    assert Enum.any?(Audit.findings(), &String.contains?(&1, "stale workflow path fingerprints"))
  end

  test "time-boxed event content is partitioned and purged with structural events intact" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "event-retention-#{System.unique_integer([:positive])}",
        name: "Event retention fixture",
        content_tier: "time_boxed",
        content_days: 1
      })

    now = DateTime.utc_now()

    eventful =
      span("ordinary span content")
      |> Map.put(:events, [
        %{
          event_index: 0,
          name: "lemieux.provider.request",
          occurred_at: now,
          attributes: %{
            "lemieux.outcome" => "error",
            "exception.message" => "content governed separately"
          },
          dropped_attributes_count: 0
        }
      ])
      |> Map.put(:dropped_events_count, 0)

    :ok = Store.persist_batch([%{project: project, spans: [eventful]}])

    event = Repo.one!(from e in SpanEvent, where: e.project_id == ^project.id)
    assert event.attributes["lemieux.outcome"] == "error"
    refute Map.has_key?(event.attributes, "exception.message")
    assert event.content_state == "retained"
    assert Repo.aggregate(SpanEventContent, :count) == 1

    Repo.update_all(SpanEventContent, set: [purge_after: DateTime.add(now, -1, :second)])

    assert Retention.purge_expired(now) == 1
    assert Repo.aggregate(SpanEventContent, :count) == 0
    assert Repo.reload!(event).content_state == "purged"
    assert Repo.aggregate(SpanEvent, :count) == 1
  end

  test "execution audit detects orphan parents and duplicate owned tool work" do
    project = Repo.get!(Project, Project.default_id())
    root = span("root")
    tool_started_at = DateTime.add(root.started_at, 100, :millisecond)

    tool = fn span_id, parent_span_id ->
      %{
        root
        | span_id: span_id,
          parent_span_id: parent_span_id,
          name: "execute_tool delegate",
          started_at: tool_started_at,
          ended_at: DateTime.add(tool_started_at, 50, :millisecond),
          attributes: %{
            "ixway.span.kind" => "tool",
            "ixway.definition.name" => "delegate"
          }
      }
    end

    spans = [
      root,
      tool.(:crypto.strong_rand_bytes(8), root.span_id),
      tool.(:crypto.strong_rand_bytes(8), root.span_id),
      tool.(:crypto.strong_rand_bytes(8), :crypto.strong_rand_bytes(8))
    ]

    :ok = Store.persist_batch([%{project: project, spans: spans}])
    findings = Audit.findings()

    assert Enum.any?(findings, &String.contains?(&1, "has an orphaned parent"))
    assert Enum.any?(findings, &String.contains?(&1, "repeats tool delegate"))
  end

  test "execution audit detects cross-project event ownership" do
    first = Repo.get!(Project, Project.default_id())

    {:ok, second} =
      Execution.create_project(%{
        slug: "event-isolation-#{System.unique_integer([:positive])}",
        name: "Event isolation"
      })

    now = DateTime.utc_now()

    eventful =
      span("safe")
      |> Map.put(:events, [
        %{
          event_index: 0,
          name: "lemieux.provider.request",
          occurred_at: now,
          attributes: %{"lemieux.outcome" => "completed"},
          dropped_attributes_count: 0
        }
      ])

    :ok = Store.persist_batch([%{project: first, spans: [eventful]}])
    Repo.update_all(SpanEvent, set: [project_id: second.id])

    assert Enum.any?(Audit.findings(), &String.contains?(&1, "crosses project boundaries"))
  end

  defp span(prompt) do
    now = DateTime.utc_now()

    %{
      trace_id: :crypto.strong_rand_bytes(16),
      span_id: :crypto.strong_rand_bytes(8),
      parent_span_id: nil,
      name: "retention-run",
      kind: "workflow",
      otel_kind: 1,
      started_at: now,
      ended_at: DateTime.add(now, 1, :second),
      status_code: 1,
      status_message: nil,
      attributes: %{"gen_ai.input.messages" => prompt},
      resource: %{"service.name" => "retention-fixture"},
      application_name: "retention-fixture",
      service_namespace: "",
      environment: "test",
      release: "1",
      workflow_name: "retention-run",
      workflow_version: "1",
      conversation_id: nil,
      scope_name: "fixture",
      scope_version: "1",
      schema_url: nil,
      links: [],
      dropped_attributes_count: 0,
      flags: 1,
      sampled: true,
      source: "sdk",
      observed_at: now
    }
  end
end
