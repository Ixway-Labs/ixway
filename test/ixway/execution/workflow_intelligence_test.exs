defmodule Ixway.Execution.WorkflowIntelligenceTest do
  use Ixway.DataCase, async: false

  alias Ixway.Execution
  alias Ixway.Execution.{Annotations, Queries, Store}
  alias Ixway.Observe.RequestRecord

  test "compares compatible outcomes and emits evidence-scoped inference-debt candidates" do
    {:ok, project} =
      Execution.create_project(%{
        slug: "workflow-intel-#{System.unique_integer([:positive])}",
        name: "Workflow intelligence fixture",
        content_tier: "metadata_only"
      })

    fixtures = [
      %{version: "1", release: "r1", variant: "control", successful: true},
      %{version: "1", release: "r1", variant: "control", successful: false},
      %{version: "2", release: "r2", variant: "treatment", successful: true}
    ]

    Enum.with_index(fixtures, 1)
    |> Enum.each(fn {fixture, index} -> persist_run(project, fixture, index) end)

    [application] = Queries.applications(project.id)
    intelligence = Queries.workflow_intelligence(project.id, application.app.id)

    assert [%{runs: 3, revisions: 2}] = intelligence.paths

    control =
      Enum.find(
        intelligence.comparisons.experiment,
        &(&1.value == "routing:control" and &1.name == "task_passed")
      )

    assert control.reported_runs == 2
    assert control.denominator == 2
    assert control.eligible_runs == 2
    assert control.successful_runs == 1
    assert control.coverage == 1.0
    assert Decimal.equal?(control.cost.cost_usd, Decimal.new("0.20"))
    assert Decimal.equal?(control.cost_per_successful_outcome, Decimal.new("0.10"))

    assert [candidate] = intelligence.debt_candidates
    assert candidate.status == :candidate
    assert candidate.kind == "model"
    assert candidate.name == "reasoner"
    assert candidate.occurrences == 3
    assert candidate.runs == 3
    assert Decimal.equal?(candidate.cost.cost_usd, Decimal.new("0.30"))
    assert candidate.replacement_build_cost == :unknown
    assert candidate.replacement_runtime_cost == :unknown

    assert [%{denominator: 3, reported_runs: 3, eligible_runs: 3, successful_runs: 2}] =
             candidate.outcome_evidence
  end

  defp persist_run(project, fixture, index) do
    trace_id = :crypto.hash(:sha256, "trace-#{index}") |> binary_part(0, 16)
    root_id = :crypto.hash(:sha256, "root-#{index}") |> binary_part(0, 8)
    model_id = :crypto.hash(:sha256, "model-#{index}") |> binary_part(0, 8)
    now = DateTime.add(DateTime.utc_now(), index, :second)

    root =
      span(
        trace_id,
        root_id,
        nil,
        "support",
        "workflow",
        now,
        2_000_000,
        attrs: %{
          "ixway.workflow.name" => "support",
          "ixway.workflow.version" => fixture.version,
          "ixway.definition.version" => fixture.version,
          "ixway.experiment.name" => "routing",
          "ixway.experiment.variant" => fixture.variant,
          "ixway.cohort" => "beta"
        },
        release: fixture.release
      )

    model =
      span(
        trace_id,
        model_id,
        root_id,
        "reasoner",
        "model",
        DateTime.add(now, 200_000, :microsecond),
        1_000_000,
        attrs: %{
          "ixway.definition.name" => "reasoner",
          "ixway.definition.version" => "2026-08"
        },
        release: fixture.release
      )

    :ok = Store.persist_batch([%{project: project, spans: [root, model]}])

    {:ok, :created} =
      Annotations.record_outcome(project, %{
        "trace_id" => Base.encode16(trace_id, case: :lower),
        "name" => "task_passed",
        "value" => fixture.successful,
        "eligible" => true,
        "source_kind" => "deterministic",
        "rubric_name" => "support-resolution",
        "rubric_version" => "1",
        "idempotency_key" => "workflow-intel-outcome-#{index}"
      })

    request =
      Repo.insert!(%RequestRecord{
        project_id: project.id,
        trace_id: trace_id,
        caller_span_id: model_id,
        requested_model: "fixture-model",
        resolved_model: "fixture-model",
        status: "complete",
        requested_at: now,
        completed_at: DateTime.add(now, 1, :second),
        cost_usd: Decimal.new("0.10"),
        cost_provenance: "fixture",
        unpriced: false,
        idempotency_key: :crypto.hash(:sha256, "request-#{index}"),
        chain_id: "workflow-intel-#{System.unique_integer([:positive])}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "row-#{index}"),
        hash_version: 1,
        inserted_at: now
      })

    :ok = Store.correlate_gateway_row(request)
  end

  defp span(trace_id, span_id, parent_span_id, name, kind, started_at, duration, opts) do
    attrs = Keyword.fetch!(opts, :attrs)
    release = Keyword.fetch!(opts, :release)

    %{
      trace_id: trace_id,
      span_id: span_id,
      parent_span_id: parent_span_id,
      name: name,
      kind: kind,
      otel_kind: 1,
      started_at: started_at,
      ended_at: DateTime.add(started_at, duration, :microsecond),
      status_code: 1,
      status_message: nil,
      attributes: attrs,
      resource: %{"service.name" => "workflow-intel", "service.version" => release},
      application_name: "workflow-intel",
      service_namespace: "",
      environment: "test",
      release: release,
      workflow_name: "support",
      workflow_version: attrs["ixway.workflow.version"],
      conversation_id: nil,
      scope_name: "ixway.fixture",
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
end
