defmodule Ixway.Demo.GatewayRehearsalServer do
  @moduledoc "Finite loopback-only ingress for the scripted gateway rehearsal; no dashboard or admin routes."
  @behaviour Plug
  import Plug.Conn
  alias Ixway.Demo.GatewayRehearsalBoundary, as: Boundary
  alias IxwayWeb.Plugs.Gateway

  @doc "Starts a loopback listener on a free port and returns its ingress URL."
  @spec start_link(state :: pid()) :: {:ok, pid(), String.t()}
  def start_link(state) do
    {:ok, pid} =
      Bandit.start_link(
        plug: {__MODULE__, [state: state]},
        scheme: :http,
        ip: {127, 0, 0, 1},
        port: 0
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    {:ok, pid, "http://127.0.0.1:#{port}"}
  end

  @impl true
  def init(opts), do: opts
  @impl true
  def call(conn, state: state) do
    workflow = conn |> get_req_header("x-ixway-workflow") |> List.first()

    if conn.method == "POST" and conn.request_path in ["/v1/messages", "/v1/chat/completions"] and
         workflow in Boundary.workflows() and admit(state, workflow) do
      Gateway.call(conn, [])
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(403, "{\"error\":\"bounded_rehearsal_only\"}")
      |> halt()
    end
  end

  defp admit(state, workflow) do
    Agent.get_and_update(state, fn current ->
      if workflow in current.ingress or length(current.ingress) >= 6,
        do: {false, current},
        else: {true, %{current | ingress: [workflow | current.ingress]}}
    end)
  end
end
