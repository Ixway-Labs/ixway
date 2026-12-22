defmodule IxwayWeb.Plugs.SensitiveRouterAction do
  @moduledoc false
  @behaviour Plug

  alias Ixway.Security.ClaudeSubscriptionCredential

  @impl true
  def init(action), do: action

  @impl true
  def call(conn, {plug, opts}) do
    ClaudeSubscriptionCredential.guard(conn, fn -> plug.call(conn, plug.init(opts)) end)
  end
end
