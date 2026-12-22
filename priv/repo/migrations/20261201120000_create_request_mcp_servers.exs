defmodule Ixway.Repo.Migrations.CreateRequestMcpServers do
  use Ecto.Migration

  # ADR-0296: the remote MCP servers a request declared to its provider, kept
  # as origin, transport and auth mode (`Ixway.Observe.MCPDeclarations`).
  # Never a token, header, tunnel id, description, path or query.
  #
  # A ledger dependent: it cascades with `gateway_requests` like
  # `request_blocks` and `raw_captures`, so billing-history retention prunes
  # it. Its one index is the unique key, which serves the writer's
  # `ON CONFLICT DO NOTHING`, the cascade and every read (each joins from the
  # request); ADR-0268 weighs any other index against its WAL.
  def change do
    create table(:request_mcp_servers, primary_key: false) do
      add :gateway_request_id,
          references(:gateway_requests, type: :binary_id, on_delete: :delete_all),
          null: false

      add :project_id, :binary_id, null: false
      add :ordinal, :smallint, null: false
      add :provider, :string, size: 32, null: false
      add :label, :string
      add :origin, :string
      add :connector_id, :string
      add :transport, :string, size: 16, null: false
      add :auth_mode, :string, size: 16, null: false
      add :requested_at, :utc_datetime_usec, null: false
    end

    create unique_index(:request_mcp_servers, [:gateway_request_id, :ordinal],
             name: :request_mcp_servers_request_ordinal_index
           )

    create constraint(:request_mcp_servers, :request_mcp_servers_transport,
             check: "transport IN ('url', 'connector', 'tunnel', 'unknown')"
           )

    create constraint(:request_mcp_servers, :request_mcp_servers_auth_mode,
             check: "auth_mode IN ('none', 'token', 'headers', 'unknown')"
           )
  end
end
