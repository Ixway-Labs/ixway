defmodule Ixway.Repo.Migrations.CreateLabeledRequestCalls do
  use Ecto.Migration

  # ADR-0279: the ephemeral tier's call anchor. A call label made from the
  # bytes in memory is paired with the call's wire id and the request that
  # carried it, then pinned to the stored tool call once accretion mints it.
  # The row is a pairing, not content.
  def change do
    create table(:labeled_request_calls, primary_key: false) do
      add :id, :binary_id, primary_key: true

      # Swept with the ledger row, as `labeled_requests` is.
      add :gateway_request_id,
          references(:gateway_requests, type: :binary_id, on_delete: :delete_all),
          null: false

      add :tool_use_id, :text, null: false
      add :use_signature, :binary, null: false
      add :result_signature, :binary, null: false

      add :call_insight_id,
          references(:call_insights, type: :binary_id, on_delete: :delete_all),
          null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # Repeated offers share a pairing only when both halves match. Wire ids
    # are supplied by clients/providers and are not globally unique.
    create unique_index(:labeled_request_calls, [:tool_use_id, :use_signature, :result_signature],
             name: :labeled_request_calls_identity_index
           )

    create index(:labeled_request_calls, [:gateway_request_id])
    create index(:labeled_request_calls, [:call_insight_id])
  end
end
