defmodule Ixway.Operator.Settings.SecurityKeys do
  @moduledoc "Keys shared by the settings catalogue and the security policy write guards."

  @browser_session_idle_key "security.browser_session_idle_minutes"
  @control_mcp_oauth_key "security.control_mcp_oauth_enabled"

  @doc "Identifies the setting whose edits advance the browser session policy."
  @spec browser_session_idle_key() :: String.t()
  def browser_session_idle_key, do: @browser_session_idle_key

  @doc "Identifies the setting governing OAuth access to the control MCP."
  @spec control_mcp_oauth_key() :: String.t()
  def control_mcp_oauth_key, do: @control_mcp_oauth_key
end
