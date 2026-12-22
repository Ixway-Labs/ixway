defmodule Ixway.Execution.SamplingTest do
  use Ixway.DataCase, async: false

  import Ecto.Query

  alias Ixway.Execution

  alias Ixway.Execution.{
    Feedback,
    IngestConflict,
    Outcome,
    Project,
    Sampling,
    Span,
    SpanContent,
    SpanEvent,
    Store,
    Trace
  }

  test "tail overrides and deterministic rates are explicit" do
    project = %Project{
      content_tier: "persistent",
      detail_sample_rate: 0.0,
      content_sample_rate: 1.0,
      tail_keep_errors: true
    }

    assert %{detail?: false, content?: false, reason: "structural_only"} =
             Sampling.decide(project, span())

    assert %{detail?: true, content?: true, reason: "tail_error"} =
             Sampling.decide(project, %{span() | status_code: 2})
  end

  test "an error tail promotes every structural span delivered for that trace" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "tail-sampling-#{System.unique_integer([:positive])}",
        name: "Tail sampling fixture",
        content_tier: "persistent",
        detail_sample_rate: 0.0,
        content_sample_rate: 0.0,
        tail_keep_errors: true
      })

    root = span()
    child = %{span() | trace_id: root.trace_id, parent_span_id: root.span_id, status_code: 2}
    :ok = Store.persist_batch([%{project: project, spans: [root, child]}])

    stored = Repo.all(from s in Span, where: s.project_id == ^project.id)
    assert length(stored) == 2
    assert Enum.all?(stored, & &1.detail_sampled)
    assert Enum.all?(stored, &(&1.sampling_reason == "tail_error"))
    refute Enum.any?(stored, & &1.content_sampled)

    assert Repo.one!(from t in Trace, where: t.project_id == ^project.id).sampling_reason ==
             "tail_error"
  end

  test "structural-only sampling retains topology and fingerprints omitted detail and content" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "sampling-#{System.unique_integer([:positive])}",
        name: "Sampling fixture",
        content_tier: "persistent",
        detail_sample_rate: 0.0,
        content_sample_rate: 1.0
      })

    :ok = Store.persist_batch([%{project: project, spans: [span()]}])
    stored = Repo.one!(from s in Span, where: s.project_id == ^project.id)

    assert stored.definition_name == "sampled-step"
    refute stored.detail_sampled
    refute stored.content_sampled
    assert stored.content_state == "sampled"
    assert stored.attributes["ixway.omitted_detail"]["count"] == 1
    assert stored.attributes["ixway.content_fingerprints"]["gen_ai.input.messages"]["bytes"] > 0
    assert Repo.aggregate(SpanContent, :count) == 0
  end

  test "a sampling policy change does not turn identical redelivery into a conflict" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "sampling-redelivery-#{System.unique_integer([:positive])}",
        name: "Sampling redelivery fixture",
        content_tier: "persistent",
        detail_sample_rate: 1.0,
        content_sample_rate: 1.0
      })

    original = span()
    :ok = Store.persist_batch([%{project: project, spans: [original]}])

    stored = Repo.one!(from s in Span, where: s.project_id == ^project.id)
    assert stored.payload_hash_version == 3

    legacy_payload =
      Map.take(stored, [
        :trace_id,
        :span_id,
        :parent_span_id,
        :gateway_request_id,
        :name,
        :kind,
        :otel_kind,
        :started_at,
        :ended_at,
        :status_code,
        :status_message,
        :attributes,
        :resource,
        :scope_name,
        :scope_version,
        :source,
        :schema_url,
        :content_state,
        :dropped_attributes_count
      ])

    legacy_hash =
      :crypto.hash(:sha256, :erlang.term_to_binary(legacy_payload, [:deterministic]))

    Repo.update_all(
      from(s in Span, where: s.id == ^stored.id),
      set: [payload_hash: legacy_hash, payload_hash_version: 1]
    )

    {:ok, project} = Execution.update_project(project.id, %{detail_sample_rate: 0.0})
    :ok = Store.persist_batch([%{project: project, spans: [original]}])

    assert Repo.aggregate(from(s in Span, where: s.project_id == ^project.id), :count) == 1

    assert Repo.aggregate(from(c in IngestConflict, where: c.project_id == ^project.id), :count) ==
             0
  end

  test "a version-two span accepts late events idempotently and detects conflicting redelivery" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "v2-events-#{System.unique_integer([:positive])}",
        name: "Version two event fixture",
        content_tier: "metadata_only"
      })

    original = span()
    :ok = Store.persist_batch([%{project: project, spans: [original]}])
    stored = Repo.one!(from s in Span, where: s.project_id == ^project.id)

    v2_hash =
      :crypto.hash(:sha256, :erlang.term_to_binary(v2_payload(original), [:deterministic]))

    Repo.update_all(
      from(s in Span, where: s.id == ^stored.id),
      set: [payload_hash: v2_hash, payload_hash_version: 2]
    )

    event = %{
      event_index: 0,
      name: "lemieux.provider.first_delta",
      occurred_at: DateTime.add(original.started_at, 25, :millisecond),
      attributes: %{"lemieux.duration_ms" => 25},
      dropped_attributes_count: 0
    }

    with_event = Map.put(original, :events, [event])
    :ok = Store.persist_batch([%{project: project, spans: [with_event]}])
    :ok = Store.persist_batch([%{project: project, spans: [with_event]}])

    assert Repo.aggregate(from(e in SpanEvent, where: e.project_id == ^project.id), :count) == 1

    assert Repo.aggregate(from(c in IngestConflict, where: c.project_id == ^project.id), :count) ==
             0

    conflicting =
      put_in(with_event, [:events, Access.at(0), :attributes, "lemieux.duration_ms"], 26)

    :ok = Store.persist_batch([%{project: project, spans: [conflicting]}])

    assert %{kind: "event"} =
             Repo.one!(from c in IngestConflict, where: c.project_id == ^project.id)
  end

  test "inline annotation content cannot bypass the project content policy" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "annotation-content-#{System.unique_integer([:positive])}",
        name: "Annotation content fixture",
        content_tier: "metadata_only"
      })

    attributes = %{
      "openinference.span.kind" => "AGENT",
      "annotations.0.annotation.name" => "correctness",
      "annotations.0.annotation.score" => 1.0,
      "annotations.0.annotation.explanation" => "private evaluator explanation",
      "annotations.0.annotation.annotator_kind" => "HUMAN",
      "ixway.outcome.name" => "private_text",
      "ixway.outcome.value.text" => "private outcome",
      "ixway.outcome.eligible" => true,
      "ixway.outcome.source_kind" => "human",
      "ixway.outcome.rubric.name" => "private-rubric",
      "ixway.outcome.rubric.version" => "1"
    }

    :ok = Store.persist_batch([%{project: project, spans: [%{span() | attributes: attributes}]}])

    feedback = Repo.one!(from f in Feedback, where: f.project_id == ^project.id)
    stored = Repo.one!(from s in Span, where: s.project_id == ^project.id)
    assert Decimal.equal?(feedback.score, Decimal.new(1))
    assert is_nil(feedback.comment)
    refute Map.has_key?(stored.attributes, "ixway.outcome.value.text")
    refute Map.has_key?(stored.attributes, "annotations.0.annotation.explanation")
    assert Repo.aggregate(from(o in Outcome, where: o.project_id == ^project.id), :count) == 0
  end

  defp span do
    now = DateTime.utc_now()

    %{
      trace_id: :crypto.strong_rand_bytes(16),
      span_id: :crypto.strong_rand_bytes(8),
      parent_span_id: nil,
      name: "sampled-step",
      kind: "agent",
      otel_kind: 1,
      started_at: now,
      ended_at: DateTime.add(now, 1, :second),
      status_code: 1,
      status_message: nil,
      attributes: %{
        "ixway.definition.name" => "sampled-step",
        "custom.high_cardinality" => "drop me",
        "gen_ai.input.messages" => "private prompt"
      },
      resource: %{"service.name" => "sampling-fixture"},
      application_name: "sampling-fixture",
      service_namespace: "",
      environment: "test",
      release: "1",
      workflow_name: "sampling-run",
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

  defp v2_payload(span) do
    Map.take(span, [
      :trace_id,
      :span_id,
      :parent_span_id,
      :name,
      :otel_kind,
      :started_at,
      :ended_at,
      :status_code,
      :status_message,
      :attributes,
      :resource,
      :scope_name,
      :scope_version,
      :schema_url,
      :links,
      :dropped_attributes_count,
      :flags
    ])
  end
end
