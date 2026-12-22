defmodule Ixway.MCP do
  @moduledoc """
  The control MCP (ADR-0281): a person's harness reads this installation and
  plans changes to it over `/api/mcp`. A plan changes nothing until the person
  approves it in Ixway.

  It is a management-plane surface, separate from the shaping-retrieval
  `/mcp` on the request path. Authority is the token holder's current
  `Ixway.Access` scope, narrowed by the token's grant scopes and projects and
  by each tool's required action. Tools never return secret values.
  """

  @typedoc "A scope a person grants to one MCP token."
  @type grant_scope :: :self_read | :findings | :admin_read | :admin_plan

  @grant_scopes [:self_read, :findings, :admin_read, :admin_plan]

  @doc "Grant scopes, in display order."
  @spec grant_scopes() :: [grant_scope()]
  def grant_scopes, do: @grant_scopes

  @doc "The wire name of a grant scope, as stored and shown."
  @spec scope_name(scope :: grant_scope()) :: String.t()
  def scope_name(:self_read), do: "self:read"
  def scope_name(:findings), do: "findings"
  def scope_name(:admin_read), do: "admin:read"
  def scope_name(:admin_plan), do: "admin:plan"

  @doc "Label and effect shown when a person grants an MCP scope."
  @spec scope_description(grant_scope()) :: {String.t(), String.t()}
  def scope_description(:self_read),
    do: {"Your own work", "Read your sessions, usage and spend, as Ask does for you."}

  def scope_description(:findings),
    do:
      {"Efficiency findings",
       "Read the efficiency findings you can see, and get their improvement prompts."}

  def scope_description(:admin_read),
    do:
      {"Settings, read-only",
       "Read setup status and redacted settings from the Settings areas you can open. Never secret values, and no changes."}

  def scope_description(:admin_plan),
    do: {"Settings, by plan", "Plan changes, applied only after you approve them in Ixway."}

  @doc "Parses a stored grant scope name."
  @spec parse_scope(name :: String.t()) :: {:ok, grant_scope()} | :error
  def parse_scope("self:read"), do: {:ok, :self_read}
  def parse_scope("findings"), do: {:ok, :findings}
  def parse_scope("admin:read"), do: {:ok, :admin_read}
  def parse_scope("admin:plan"), do: {:ok, :admin_plan}
  def parse_scope(_), do: :error
end
