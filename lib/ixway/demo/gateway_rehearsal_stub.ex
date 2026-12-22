defmodule Ixway.Demo.GatewayRehearsalStub do
  @moduledoc "A finite, authored Anthropic mock; never forwards requests or redirects."
  @behaviour Plug
  import Plug.Conn
  alias Ixway.Demo.GatewayRehearsalBoundary, as: Boundary

  @doc "Starts the scripted upstream on a free loopback port and returns its URL."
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

    backend =
      if String.starts_with?(conn.request_path, "/fallback/"), do: "fallback", else: "primary"

    case read_body(conn, length: 32_768, read_timeout: 2_000) do
      {:ok, bytes, advanced} -> handle_body(advanced, workflow, backend, bytes, state)
      {:more, _bytes, advanced} -> refusal(advanced)
      {:error, _reason} -> refusal(conn)
    end
  end

  defp handle_body(conn, workflow, backend, bytes, state) do
    with {:ok, %{} = body} <- Jason.decode(bytes),
         case_id when not is_nil(case_id) <- case_id(workflow, bytes),
         true <- body["model"] in [Boundary.model(), Boundary.fallback_model()],
         true <- admit(state, case_id, backend, body["model"]) do
      respond(conn, case_id, backend, body)
    else
      _ -> refusal(conn)
    end
  end

  defp refusal(conn), do: send_resp(conn, 400, "invalid or exhausted fictional rehearsal")

  defp case_id(workflow, bytes) do
    Enum.find(Boundary.cases(), fn case_id ->
      (is_nil(workflow) or Boundary.workflow(case_id) == workflow) and
        String.contains?(bytes, "Synthetic gateway rehearsal #{case_id}.")
    end)
  end

  defp admit(state, case_id, backend, model) do
    Agent.get_and_update(state, fn current ->
      if length(current.hits) < 12 do
        hit = %{case_id: case_id, backend: backend, model: model}
        {true, %{current | hits: current.hits ++ [hit]}}
      else
        {false, current}
      end
    end)
  end

  defp respond(conn, "failover", "primary", _body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("retry-after", "0")
    |> send_resp(
      429,
      Jason.encode!(%{
        type: "error",
        error: %{type: "rate_limit_error", message: "Scripted loopback refusal"}
      })
    )
  end

  defp respond(conn, case_id, _backend, body) do
    if case_id == "keepalive", do: Process.sleep(180)

    if body["stream"] do
      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
      frames = frames(body["model"], case_id == "interrupted")

      stream_frames(conn, frames)
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{
          id: "demo_gateway_response",
          type: "message",
          role: "assistant",
          model: body["model"],
          content: [%{type: "text", text: "Fictional gateway rehearsal complete."}],
          stop_reason: "end_turn",
          stop_sequence: nil,
          usage: %{input_tokens: 12, output_tokens: 3}
        })
      )
    end
  end

  defp stream_frames(conn, frames) do
    Enum.reduce_while(frames, conn, fn frame, current ->
      case chunk(current, frame) do
        {:ok, next} -> {:cont, next}
        {:error, _} -> {:halt, current}
      end
    end)
  end

  defp frames(model, interrupted?) do
    start =
      frame("message_start", %{
        type: "message_start",
        message: %{
          id: "demo_gateway_response",
          type: "message",
          role: "assistant",
          content: [],
          model: model,
          stop_reason: nil,
          stop_sequence: nil,
          usage: %{input_tokens: 12, output_tokens: 0}
        }
      })

    if interrupted? do
      [
        start,
        frame("error", %{
          type: "error",
          error: %{type: "overloaded_error", message: "Scripted midstream failure"}
        })
      ]
    else
      [
        start,
        frame("content_block_start", %{
          type: "content_block_start",
          index: 0,
          content_block: %{type: "text", text: ""}
        }),
        frame("content_block_delta", %{
          type: "content_block_delta",
          index: 0,
          delta: %{type: "text_delta", text: "Fictional gateway rehearsal complete."}
        }),
        frame("content_block_stop", %{type: "content_block_stop", index: 0}),
        frame("message_delta", %{
          type: "message_delta",
          delta: %{stop_reason: "end_turn", stop_sequence: nil},
          usage: %{output_tokens: 3}
        }),
        frame("message_stop", %{type: "message_stop"})
      ]
    end
  end

  defp frame(event, body), do: "event: #{event}\ndata: #{Jason.encode!(body)}\n\n"
end
