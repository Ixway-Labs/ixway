defmodule Ixway.Execution.ExecutionFixtureTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test
  import Ecto.Query

  alias Ixway.Execution

  alias Ixway.Execution.{
    Annotations,
    Audit,
    IngestConflict,
    Project,
    Queries,
    Span,
    SpanContent,
    SpanEvent,
    SpanEventContent,
    SpanLink
  }

  alias IxwayWeb.Plugs.TelemetryIngest

  @trace_hex "11111111111111111111111111111111"

  test "multi-step fixture preserves parallel branches, retry, retrieval, approval, and outcome" do
    project = Repo.get!(Project, Project.default_id())

    {:ok, _credential, token} =
      Execution.create_credential(project.id, %{
        name: "fixture-#{System.unique_integer([:positive])}"
      })

    body = File.read!("test/support/fixtures/execution/multi_step_otlp.json")

    response =
      conn(:post, "/v1/traces", body)
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> TelemetryIngest.call([])

    assert response.status == 200
    assert Repo.aggregate(Span, :count) == 7
    assert Repo.aggregate(SpanLink, :count) == 1
    assert Repo.aggregate(SpanContent, :count) == 0

    kinds = Repo.all(Span) |> MapSet.new(& &1.kind)
    assert MapSet.subset?(MapSet.new(~w(workflow retrieval agent guardrail tool approval)), kinds)

    assert {:ok, :created} =
             Annotations.record_outcome(project, %{
               "trace_id" => @trace_hex,
               "name" => "ticket_resolved",
               "value" => true,
               "eligible" => true,
               "source_kind" => "business_system",
               "rubric_name" => "support-resolution",
               "rubric_version" => "1",
               "idempotency_key" => "ticket-4242-resolved"
             })

    [application] = Queries.applications(project.id)
    assert application.runs == 1
    assert application.eligible_outcomes == 1
    assert application.successful_outcomes == 1

    assert {:ok, run} = Queries.run(project.id, application.app.id, @trace_hex)
    assert run.elapsed_us == 9_000_000
    assert run.critical_path_us == run.workflow.critical_active_us
    assert run.critical_path_us > 0
    assert run.workflow.decomposition.approval_us == 2_400_000
    assert Enum.count(run.spans, &(&1.parent_span_id == run.trace.root_span_id)) == 4
    assert [%{name: "ticket_resolved"}] = run.outcomes

    intelligence = Queries.workflow_intelligence(project.id, application.app.id)
    assert [%{runs: 1, revisions: 1} = path] = intelligence.paths

    assert Enum.any?(
             path.nodes,
             &(&1.kind == "retrieval" and &1.name == "retrieve-account-history")
           )

    assert [%{name: "ticket_resolved", denominator: 1, eligible_runs: 1, coverage: 1.0}] =
             intelligence.comparisons.workflow_version

    assert Enum.any?(intelligence.findings, &(&1.kind == :retrieval_efficiency))
    assert Enum.any?(intelligence.findings, &(&1.kind == :tool_efficiency))
    assert intelligence.debt_candidates == []
  end

  test "Lemieux OTLP fixture crosses decoder, sampling, persistence, workflow, and queries" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "lemieux-conformance-#{System.unique_integer([:positive])}",
        name: "Lemieux conformance",
        detail_sample_rate: 0.0,
        tail_keep_errors: false,
        content_tier: "metadata_only"
      })

    {:ok, _credential, token} =
      Execution.create_credential(project.id, %{
        name: "lemieux-fixture-#{System.unique_integer([:positive])}"
      })

    body = File.read!("test/support/fixtures/execution/lemieux_otlp.json")
    refute body =~ "prompt"
    refute body =~ "completion"
    refute body =~ "authorization"
    refute body =~ "exception.message"

    assert 200 == ingest(body, token).status

    spans = Repo.all(from s in Span, where: s.project_id == ^project.id)
    events = Repo.all(from e in SpanEvent, where: e.project_id == ^project.id)

    assert length(spans) == 11
    assert length(events) == 4
    assert Repo.aggregate(SpanContent, :count) == 0
    assert Repo.aggregate(SpanEventContent, :count) == 0
    assert Enum.all?(spans, &(!&1.detail_sampled and &1.sampling_reason == "structural_only"))

    assert %{kind: "queue", operation_name: "provider_wait", definition_name: "provider_wait"} =
             Enum.find(spans, &(&1.operation_name == "provider_wait"))

    assert %{kind: "custom", definition_name: "turn", provider_name: "anthropic"} =
             Enum.find(spans, &(&1.operation_name == "turn" and &1.model_name == "fixture-model"))

    assert %{kind: "agent", agent_role: "subagent", adapter: "lemieux"} =
             Enum.find(spans, &(&1.agent_role == "subagent"))

    assert %{kind: "tool", definition_name: "delegate"} =
             Enum.find(spans, &(&1.operation_name == "tool"))

    assert %{attributes: %{"lemieux.duration_ms" => 800}} =
             Enum.find(events, &(&1.name == "lemieux.provider.first_delta"))

    [application] = Queries.applications(project.id)

    assert {:ok, run} =
             Queries.run(
               project.id,
               application.app.id,
               "22222222222222222222222222222222"
             )

    assert run.workflow.decomposition.agent_us > 0
    assert run.workflow.decomposition.custom_us > 0
    assert run.workflow.decomposition.queue_us == 200_000
    assert length(run.events) == 4
    assert Audit.findings() == []

    assert 200 == ingest(body, token).status
    assert Repo.aggregate(from(s in Span, where: s.project_id == ^project.id), :count) == 11
    assert Repo.aggregate(from(e in SpanEvent, where: e.project_id == ^project.id), :count) == 4
    assert Repo.aggregate(IngestConflict, :count) == 0

    conflicting = String.replace(body, "\"intValue\": \"800\"", "\"intValue\": \"801\"")
    assert 200 == ingest(conflicting, token).status
    assert Repo.aggregate(IngestConflict, :count) == 1
  end

  defp ingest(body, token) do
    conn(:post, "/v1/traces", body)
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> TelemetryIngest.call([])
  end
end
