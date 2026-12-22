defmodule IxwayWeb.AgentsRoutesTest do
  @moduledoc """
  Composition, MCP servers and Network moved under Organization › Observe ›
  Agents (`/agents/...`). Every old address still lands on the same page,
  with its path segments and query string intact, and `/agents` opens
  Composition.
  """

  use IxwayWeb.ConnCase, async: true

  setup :register_and_log_in_user

  test "every old address redirects under /agents, keeping segments and query", %{conn: conn} do
    for {old, new} <- [
          {"/agents", "/agents/composition"},
          {"/agents?window=month", "/agents/composition?window=month"},
          {"/composition", "/agents/composition"},
          {"/composition?window=all&tool=Bash", "/agents/composition?window=all&tool=Bash"},
          {"/mcp-servers", "/agents/mcp-servers"},
          {"/mcp-servers?window=month", "/agents/mcp-servers?window=month"},
          {"/mcp-servers/github", "/agents/mcp-servers/github"},
          {"/mcp-servers/unnamed%3Aprovider?key=a",
           "/agents/mcp-servers/unnamed%3Aprovider?key=a"},
          {"/network", "/agents/network"},
          {"/network/hosts/api.github.com", "/agents/network/hosts/api.github.com"},
          {"/network/categories/code_hosting?window=day",
           "/agents/network/categories/code_hosting?window=day"}
        ] do
      assert conn |> get(old) |> redirected_to() == new, old
    end
  end

  test "an anonymous visitor is sent to log in, not through the redirect" do
    conn = Phoenix.ConnTest.build_conn()
    assert conn |> get("/mcp-servers") |> redirected_to() == "/users/log-in"
  end
end
