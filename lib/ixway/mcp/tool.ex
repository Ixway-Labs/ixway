defmodule Ixway.MCP.Tool do
  @moduledoc """
  One MCP tool definition.

  `grant_scope` is the token scope the tool needs. `required_action` is the
  `Ixway.Access` action the holder must currently hold in at least one
  project (or globally), or `nil` when the toolset's own reader does the full
  check. Annotations are client hints only; they never authorize.
  """

  @enforce_keys [:name, :description, :input_schema, :grant_scope]
  defstruct [
    :name,
    :title,
    :description,
    :input_schema,
    :output_schema,
    :grant_scope,
    :required_action,
    annotations: %{"readOnlyHint" => true, "destructiveHint" => false, "openWorldHint" => false}
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          title: String.t() | nil,
          description: String.t(),
          input_schema: map(),
          output_schema: map() | nil,
          grant_scope: Ixway.MCP.grant_scope(),
          required_action: atom() | nil,
          annotations: map()
        }
end
