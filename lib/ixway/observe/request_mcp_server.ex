defmodule Ixway.Observe.RequestMCPServer do
  @moduledoc """
  One remote MCP server a request declared to its provider (ADR-0296): the
  provider, label, URL origin, connector id, transport and whether
  authentication was supplied. Read from the protected request body by
  `Ixway.Observe.MCPDeclarations` and written by `Ixway.Observe.Writer` with
  the request's storage.

  A ledger dependent: deleted with its `gateway_requests` row. It holds no
  credential, header, tunnel id, description, path or query.
  """

  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "request_mcp_servers" do
    field :gateway_request_id, :binary_id
    field :project_id, :binary_id
    field :ordinal, :integer
    field :provider, :string
    field :label, :string
    field :origin, :string
    field :connector_id, :string
    field :transport, :string
    field :auth_mode, :string
    field :requested_at, :utc_datetime_usec
  end
end
