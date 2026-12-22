defmodule Ixway.Execution.CorrelationClaimsTest do
  use Ixway.DataCase, async: false

  alias Ixway.Execution
  alias Ixway.Execution.{Correlation, Store}
  alias Ixway.Observe.RequestRecord

  setup do
    %{project: project!("claims")}
  end

  defp project!(prefix) do
    {:ok, project} =
      Execution.create_project(%{
        slug: "#{prefix}-#{System.unique_integer([:positive])}",
        name: "Correlation claims",
        content_tier: "metadata_only"
      })

    project
  end

  defp request!(project, attrs \\ %{}) do
    now = DateTime.utc_now()
    n = System.unique_integer([:positive])

    Repo.insert!(
      struct!(
        RequestRecord,
        Map.merge(
          %{
            project_id: project.id,
            requested_model: "m",
            resolved_model: "m",
            status: "ok",
            requested_at: now,
            completed_at: now,
            unpriced: false,
            idempotency_key: :crypto.hash(:sha256, "claim-#{n}"),
            chain_id: "claim-#{n}",
            chain_seq: 1,
            row_hash: :crypto.hash(:sha256, "row-#{n}"),
            hash_version: 1,
            inserted_at: now
          },
          attrs
        )
      )
    )
  end

  defp claiming_span(request_id, app_name) do
    %{
      trace_id: :crypto.strong_rand_bytes(16),
      span_id: :crypto.strong_rand_bytes(8),
      parent_span_id: nil,
      name: "model-call",
      kind: "model",
      otel_kind: 3,
      started_at: DateTime.utc_now(),
      ended_at: DateTime.utc_now(),
      status_code: 1,
      status_message: nil,
      attributes: %{"ixway.request.id" => request_id},
      resource: %{"service.name" => app_name},
      application_name: app_name,
      service_namespace: "",
      environment: "test",
      release: "v1",
      workflow_name: nil,
      workflow_version: nil,
      conversation_id: nil,
      scope_name: "claims-test",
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

  defp ingest(project, span), do: :ok = Store.persist_batch([%{project: project, spans: [span]}])
  defp linked?(request_id), do: Repo.get_by(Correlation, gateway_request_id: request_id) != nil

  test "a request whose header application differs from service.name still links", %{
    project: project
  } do
    request = request!(project, %{application_name: "payments"})
    ingest(project, claiming_span(request.id, "payments-service"))
    assert linked?(request.id)
  end

  test "a request of another project is never linked", %{project: project} do
    request = request!(project!("claims-other"))
    ingest(project, claiming_span(request.id, "anything"))
    refute linked?(request.id)
  end

  test "a pending cross-project claim is revoked when the row settles, in any project", %{
    project: project
  } do
    other = project!("claims-owner")
    legit_id = Ecto.UUID.generate()
    foreign_id = Ecto.UUID.generate()
    ingest(project, claiming_span(legit_id, "payments"))
    ingest(project, claiming_span(foreign_id, "intruder"))
    assert linked?(legit_id)
    assert linked?(foreign_id)

    legit = request!(project, %{id: legit_id, application_name: "other-name"})
    foreign = request!(other, %{id: foreign_id})
    assert :ok = Store.correlate_gateway_rows([legit, foreign])

    assert linked?(legit_id)
    refute linked?(foreign_id)
  end
end
