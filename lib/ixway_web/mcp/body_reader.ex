defmodule IxwayWeb.MCP.BodyReader do
  @moduledoc """
  `Plug.Parsers`' body reader, capping the control MCP's bodies.

  Most dashboard and API bodies have a limit sized for uploads. A control
  MCP message is one JSON-RPC request, so
  `/api/mcp` reads at most #{div(256 * 1024, 1024)} KB; a longer body makes
  `Plug.Parsers` raise its 413, which `IxwayWeb.ErrorJSON` answers as a JSON
  envelope because `IxwayWeb.MachineApi` marked the path JSON. The OAuth
  token route reads at most 16 KB, including path spellings the router
  normalizes. Other paths keep their parser options.
  """

  @path "/api/mcp"
  @max_body 256 * 1024
  @max_oauth_body 16 * 1024

  @doc "The most bytes a control MCP body may carry."
  @spec max_body() :: pos_integer()
  def max_body, do: @max_body

  @doc "Reads the body with the control MCP or OAuth token limit where applicable."
  @spec read_body(conn :: Plug.Conn.t(), opts :: keyword()) ::
          {:ok, binary(), Plug.Conn.t()} | {:more, binary(), Plug.Conn.t()} | {:error, term()}
  def read_body(%Plug.Conn{} = conn, opts) do
    opts =
      case limit(conn) do
        nil -> opts
        cap -> Keyword.put(opts, :length, min(Keyword.get(opts, :length, cap), cap))
      end

    Plug.Conn.read_body(conn, opts)
  end

  defp limit(%Plug.Conn{private: %{ixway_mcp_oauth_token: true}}), do: @max_oauth_body

  defp limit(%Plug.Conn{request_path: path}) do
    if path == @path or String.starts_with?(path, @path <> "/") do
      @max_body
    end
  end
end
