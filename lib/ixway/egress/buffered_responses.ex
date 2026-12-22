defmodule Ixway.Egress.BufferedResponses do
  @moduledoc """
  Collects a native Responses stream for a non-streaming client.

  The terminal response object is returned intact, including custom tools,
  reasoning and extension fields. No partial response reaches the client.
  Buffering is bounded by the gateway's settlement-copy limit; exceeding it,
  a missing terminal event or a drain abandons the upstream read.
  """

  alias Ixway.Dialect.SSE
  alias Ixway.Egress.{Passthrough, ProviderFailure, Pump, Request, Result}
  alias Ixway.Egress.StreamEnd
  alias Ixway.Operator.Settings

  @doc "Collects the terminal Responses object for a non-streaming client within the settlement copy limit."
  @spec execute(Request.t(), Plug.Conn.t()) ::
          {:ok, Plug.Conn.t(), Result.t()}
          | {:upstream_error, Plug.Conn.t(), Result.t()}
          | {:error, Plug.Conn.t(), term()}
  def execute(request, conn) do
    started_at = DateTime.utc_now()
    limit = Settings.value!("gateway.max_settlement_copy_bytes")
    finch = Finch.build(:post, request.url, request.headers, request.body)

    case Pump.run(fn -> read(finch, request.receive_timeout, limit) end) do
      {:ok, {:ok, acc}} -> finish(acc, conn, started_at, request.safety_fallback)
      {:ok, {:error, reason}} -> {:error, conn, reason}
      {:cut, reason} -> {:error, conn, StreamEnd.cancellation_reason(reason)}
    end
  end

  defp read(finch, timeout, limit) do
    acc = %{status: nil, headers: [], chunks: [], bytes: 0, overflow: false, first_byte_at: nil}

    case Finch.stream_while(finch, Ixway.Finch, acc, &frame(&1, &2, limit),
           receive_timeout: timeout
         ) do
      {:ok, %{overflow: true}} -> {:error, :response_too_large}
      result -> result
    end
  end

  defp frame({:status, status}, acc, _limit), do: {:cont, %{acc | status: status}}

  defp frame({kind, headers}, acc, _limit) when kind in [:headers, :trailers],
    do: {:cont, %{acc | headers: acc.headers ++ headers}}

  defp frame({:data, data}, acc, limit) do
    if acc.bytes + byte_size(data) > limit do
      {:halt, %{acc | overflow: true}}
    else
      {:cont,
       %{
         acc
         | chunks: [data | acc.chunks],
           bytes: acc.bytes + byte_size(data),
           first_byte_at: acc.first_byte_at || DateTime.utc_now()
       }}
    end
  end

  defp finish(acc, conn, started_at, safety_fallback) do
    raw = acc.chunks |> Enum.reverse() |> IO.iodata_to_binary()

    result = %Result{
      http_status: acc.status,
      headers: acc.headers,
      body: raw,
      upstream_started_at: started_at,
      first_byte_at: acc.first_byte_at,
      completed_at: DateTime.utc_now(),
      upstream_request_id: Passthrough.upstream_request_id(acc.headers),
      # The provider's terminal response object, re-encoded but not
      # rewritten: what it says served the response is the provider's word.
      origin: :upstream
    }

    if acc.status >= 400 do
      {:upstream_error, conn, result}
    else
      case terminal(raw) do
        nil ->
          {:error, conn, :incomplete_response}

        response ->
          deliver(response, conn, result, safety_fallback)
      end
    end
  end

  defp deliver(response, conn, result, safety_fallback) do
    body = Jason.encode!(response)
    result = %{result | body: body, headers: [{"content-type", "application/json"}]}

    if safety_fallback and ProviderFailure.safety_refusal?(response) do
      {:upstream_error, conn, %{result | error: :safety_refusal}}
    else
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(result.http_status, body)

      {:ok, conn, %{result | relayed: true}}
    end
  end

  defp terminal(raw) do
    {response, items, pending, invalid?} =
      raw |> SSE.parse_json() |> Enum.reduce({nil, %{}, MapSet.new(), false}, &event/2)

    case {response, invalid?} do
      {%{"status" => "completed", "output" => []} = response, false} ->
        if MapSet.size(pending) == 0,
          do: %{
            response
            | "output" => items |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
          }

      {%{} = response, false} ->
        response

      _ ->
        nil
    end
  end

  defp event(
         %{json: %{"type" => type, "response" => %{} = response}},
         {_response, items, pending, invalid?}
       )
       when type in ["response.completed", "response.incomplete", "response.failed"],
       do: {response, items, pending, invalid?}

  defp event(
         %{json: %{"type" => "response.output_item.added", "output_index" => index}},
         {response, items, pending, invalid?}
       )
       when is_integer(index) and index >= 0,
       do: {response, items, MapSet.put(pending, index), invalid?}

  defp event(
         %{
           json: %{
             "type" => "response.output_item.done",
             "output_index" => index,
             "item" => %{} = item
           }
         },
         {response, items, pending, invalid?}
       )
       when is_integer(index) and index >= 0 do
    conflict? = Map.has_key?(items, index) and items[index] != item
    {response, Map.put(items, index, item), MapSet.delete(pending, index), invalid? or conflict?}
  end

  defp event(%{json: %{"type" => "error"}}, {response, items, pending, _invalid?}),
    do: {response, items, pending, true}

  defp event(%{json: nil, data: data}, {response, items, pending, invalid?}),
    do: {response, items, pending, invalid? or data != "[DONE]"}

  defp event(_event, state), do: state
end
