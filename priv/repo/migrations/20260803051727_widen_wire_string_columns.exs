defmodule Ixway.Repo.Migrations.WidenWireStringColumns do
  use Ecto.Migration

  # Every column here receives a value the client controls: session/agent
  # headers, the model string, the request path with its forwarded query
  # string. At varchar(255) an over-long value fails the insert, and a failed
  # ingest insert is a request that was served but never billed. Text has no
  # length ceiling in Postgres and no performance cost over varchar.
  @wire_columns [
    {:gateway_requests,
     [
       :session_id,
       :agent_id,
       :parent_agent_id,
       :requested_model,
       :resolved_model,
       :backend_id,
       :upstream_request_id
     ]},
    {:raw_captures, [:path]}
  ]

  def up do
    for {table, columns} <- @wire_columns, column <- columns do
      execute("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE text")
    end
  end

  def down do
    for {table, columns} <- @wire_columns, column <- columns do
      execute("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE varchar(255)")
    end
  end
end
