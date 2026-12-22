defmodule Ixway.Demo.Observed.Server do
  @moduledoc "Private gateway/discovery listener; no dashboard or administrative routes."
  @behaviour Plug
  alias IxwayWeb.Plugs.Gateway
  @impl true
  def init(opts), do: opts
  @impl true
  def call(%{method: "GET", request_path: "/.well-known/ixway"} = conn, _opts) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(IxwayWeb.APIContract.instance()))
  end

  def call(conn, _opts), do: Gateway.call(conn, [])

  @doc "Starts the private gateway and discovery listener and returns its loopback URL."
  @spec start_link() :: {:ok, pid(), String.t()}
  def start_link do
    {:ok, pid} = Bandit.start_link(plug: __MODULE__, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    {:ok, pid, "http://127.0.0.1:#{port}"}
  end
end
