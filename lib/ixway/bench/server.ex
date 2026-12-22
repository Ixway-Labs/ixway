defmodule Ixway.Bench.Server do
  @moduledoc """
  A minimal Bandit host for `mix bench.overhead`: the gateway plug over a
  real socket with no Phoenix endpoint around it, so the measurement is
  ixway's hot path and nothing else.

  The one thing it will do beyond calling the plug is apply a seeded
  `Ixway.Bench.Regression` first — deliberate hot-path work, in the request's
  own process, used to prove the ratchet's gates can actually fail. It is
  inert unless a run asks for it.
  """

  @behaviour Plug

  alias Ixway.Bench.Regression
  alias IxwayWeb.Plugs.Gateway
  alias Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    Regression.apply_to_request(opts[:regression], conn)

    conn = Gateway.call(conn, [])

    if conn.halted do
      conn
    else
      conn |> Conn.send_resp(404, "not a gateway path") |> Conn.halt()
    end
  end

  @doc """
  Starts the bench gateway server on an ephemeral loopback port; returns its
  base URL. `:regression` arms a seeded regression for every request.
  """
  @spec start(keyword()) :: String.t()
  def start(opts \\ []) do
    Regression.arm(opts[:regression])

    {:ok, pid} =
      Bandit.start_link(plug: {__MODULE__, opts}, scheme: :http, ip: :loopback, port: 0)

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end
