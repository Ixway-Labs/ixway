defmodule Ixway.Demo.GatewayRehearsalStubTest do
  use ExUnit.Case, async: false
  alias Ixway.Demo.GatewayRehearsalBoundary, as: Boundary
  alias Ixway.Demo.GatewayRehearsalStub, as: Stub

  setup do
    state = start_supervised!({Agent, fn -> %{hits: [], ingress: []} end})

    stub =
      start_supervised!(
        {Bandit, plug: {Stub, [state: state]}, scheme: :http, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(stub)
    %{port: port}
  end

  for rejected <- [:invalid_json, :json_scalar, :partial_body] do
    @rejected rejected
    test "#{rejected} refusal preserves the next request on its real keep-alive socket", %{
      port: port
    } do
      bad =
        case @rejected do
          :invalid_json -> "{"
          :json_scalar -> "null"
          :partial_body -> String.duplicate("x", 40_000)
        end

      good =
        Jason.encode!(%{
          model: Boundary.model(),
          stream: false,
          messages: [%{role: "user", content: "Synthetic gateway rehearsal buffered."}]
        })

      {:ok, socket} =
        :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :http_bin], 1_000)

      try do
        :ok = :gen_tcp.send(socket, request(bad) <> request(good))
        assert response(socket) == 400
        assert response(socket) == 200
      after
        :gen_tcp.close(socket)
      end
    end
  end

  defp request(body),
    do:
      "POST /primary/v1/messages HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-type: application/json\r\nx-ixway-workflow: #{Boundary.workflow("buffered")}\r\ncontent-length: #{byte_size(body)}\r\n\r\n#{body}"

  defp response(socket) do
    :ok = :inet.setopts(socket, packet: :http_bin)
    {:ok, {:http_response, _version, status, _reason}} = :gen_tcp.recv(socket, 0, 1_000)
    length = headers(socket, nil)
    :ok = :inet.setopts(socket, packet: :raw)
    {:ok, body} = :gen_tcp.recv(socket, length, 1_000)
    assert byte_size(body) == length
    status
  end

  defp headers(socket, length) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, :http_eoh} ->
        length

      {:ok, {:http_header, _, name, _, value}} ->
        next =
          if String.downcase(to_string(name)) == "content-length",
            do: String.to_integer(value),
            else: length

        headers(socket, next)
    end
  end
end
