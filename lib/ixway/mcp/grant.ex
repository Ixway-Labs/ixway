defmodule Ixway.MCP.Grant do
  @moduledoc """
  What one authenticated MCP token grants, as loaded at the start of a call.

  A grant never confers authority by itself: `Ixway.MCP.Tokens.scope_for/1`
  reloads the holder's current scope, and each tool still checks its required
  action. `project_ids` of `:all` means every project the holder may read.
  """

  @enforce_keys [:token_id, :user_id, :scopes, :project_ids, :revision, :expires_at]
  defstruct [:token_id, :user_id, :scopes, :project_ids, :revision, :expires_at, :name]

  @type t :: %__MODULE__{
          token_id: Ecto.UUID.t(),
          user_id: Ecto.UUID.t(),
          name: String.t() | nil,
          scopes: MapSet.t(Ixway.MCP.grant_scope()),
          project_ids: :all | [Ecto.UUID.t()],
          revision: pos_integer(),
          expires_at: DateTime.t()
        }

  @doc "Whether the grant includes a scope."
  @spec has?(grant :: t(), scope :: Ixway.MCP.grant_scope()) :: boolean()
  def has?(%__MODULE__{scopes: scopes}, scope), do: MapSet.member?(scopes, scope)

  @doc "Narrows project ids to those the grant covers."
  @spec narrow(grant :: t(), project_ids :: [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def narrow(%__MODULE__{project_ids: :all}, project_ids), do: project_ids

  def narrow(%__MODULE__{project_ids: allowed}, project_ids),
    do: Enum.filter(project_ids, &(&1 in allowed))
end
