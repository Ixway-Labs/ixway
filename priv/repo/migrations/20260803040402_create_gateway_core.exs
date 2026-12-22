defmodule Ixway.Repo.Migrations.CreateGatewayCore do
  use Ecto.Migration

  def change do
    create table(:virtual_keys, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :key_hash, :binary, null: false
      add :status, :string, null: false, default: "active"
      add :budget_usd, :decimal
      add :budget_window, :string
      add :raw_capture, :boolean, null: false, default: true

      timestamps(type: :utc_datetime)
    end

    create unique_index(:virtual_keys, [:name])
    create unique_index(:virtual_keys, [:key_hash])

    # Effective-dated, provenance-tagged price rows.
    # The time dimension and provenance must exist from the first row —
    # retrofitting them silently mutates every historical cost.
    create table(:price_rows, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :pattern, :string, null: false
      add :usage_type, :string, null: false
      add :usd_per_million, :decimal, null: false
      add :effective_from, :utc_datetime, null: false
      add :effective_to, :utc_datetime
      add :provenance, :string, null: false
      add :source_ref, :string
      add :backend_id, :string

      timestamps(type: :utc_datetime)
    end

    create index(:price_rows, [:pattern, :usage_type])

    # One row per proxied request — written only by the ingest pipeline,
    # never by the request path.
    create table(:gateway_requests, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :virtual_key_id, references(:virtual_keys, type: :binary_id, on_delete: :nilify_all)

      add :session_id, :string
      add :agent_id, :string
      add :parent_agent_id, :string
      add :session_source, :string

      add :requested_model, :string
      add :resolved_model, :string
      add :backend_id, :string
      add :ingress_dialect, :string
      add :egress_path, :string
      add :stream, :boolean
      add :status, :string, null: false
      add :http_status, :integer
      add :error, :map

      add :requested_at, :utc_datetime_usec, null: false
      add :upstream_started_at, :utc_datetime_usec
      add :first_byte_at, :utc_datetime_usec
      add :completed_at, :utc_datetime_usec

      # Normalized usage plus the verbatim provider usage JSON — new provider
      # fields must be re-derivable. NULL usage stays NULL; coercing to 0
      # poisons prefix chaining.
      add :usage, :map
      add :usage_json, :map
      add :input_includes_cached, :boolean

      add :cost_usd, :decimal
      add :cost_provenance, :string
      add :unpriced, :boolean, null: false, default: false

      # Counterfactual: derived figure plus every input needed to re-derive it
      # under a corrected methodology.
      add :baseline_model, :string
      add :baseline_cost_usd, :decimal
      add :saving_usd, :decimal
      add :counterfactual, :map
      add :policy_source, :string, null: false, default: "oss_default"

      add :routing_decision, :map
      add :interrupted, :boolean, null: false, default: false
      add :client_retry_count, :integer
      add :upstream_request_id, :string
      add :auth_mode, :string

      # Ingest-dedup key: capture-intrinsic inputs only.
      add :idempotency_key, :binary, null: false

      # Tamper-evident hash chain, per node.
      add :chain_id, :string, null: false
      add :chain_seq, :bigint, null: false
      add :row_hash, :binary, null: false
      add :prev_row_hash, :binary

      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:gateway_requests, [:idempotency_key])
    create unique_index(:gateway_requests, [:chain_id, :chain_seq])
    create index(:gateway_requests, [:virtual_key_id, :requested_at])
    create index(:gateway_requests, [:session_id])
    create index(:gateway_requests, [:requested_at])

    # Raw-first capture: verbatim bodies, scrubbed headers, chunk timings.
    # Every derived table must be reproducible by replaying these rows.
    create table(:raw_captures, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :gateway_request_id,
          references(:gateway_requests, type: :binary_id, on_delete: :delete_all),
          null: false

      add :method, :string, null: false
      add :path, :string, null: false
      add :request_headers, :map
      add :response_headers, :map
      add :request_body, :binary
      add :response_body, :binary
      add :chunk_timings, {:array, {:array, :bigint}}

      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:raw_captures, [:gateway_request_id])
  end
end
