defmodule Ixway.Repo.Migrations.AddMcpServerToToolCallOutcomes do
  use Ecto.Migration

  # Codex names an MCP call's server and its transport origin on each
  # `codex.tool_result`: `stdio` for a local process, else the configured
  # URL's origin (scheme, host, port; never a path or credentials). Nullable
  # and default-free, so adding them rewrites no rows; earlier outcomes keep
  # NULL.
  def change do
    alter table(:tool_call_outcomes) do
      add :mcp_server, :text
      add :mcp_server_origin, :text
    end
  end
end
