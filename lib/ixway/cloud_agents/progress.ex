defmodule Ixway.CloudAgents.Progress do
  @moduledoc false

  alias Ixway.CloudAgents.Client
  alias Ixway.Dialect.SSE

  # Read only resumable status events. The provider's text, reasoning and
  # tool events can contain workspace content and never reach the browser.
  @boundary ["\r\n\r\n", "\r\n\n", "\n\r\n", "\n\n"]
  @limit 64_000

  @doc "Accepts an absent cursor or a bounded event ID safe to send in the resume header."
  @spec cursor?(cursor :: term()) :: boolean()
  def cursor?(nil), do: true

  def cursor?(cursor),
    do: is_binary(cursor) and Regex.match?(~r/\A[A-Za-z0-9_.:-]{1,200}\z/, cursor)

  @doc "Buffers a bounded stream until a new status event for the expected run is available."
  @spec collect(
          event :: {:data, binary()},
          exchange :: {Req.Request.t(), Req.Response.t()},
          run_id :: String.t(),
          previous :: String.t() | nil
        ) :: {:halt | :cont, {Req.Request.t(), Req.Response.t()}}
  def collect({:data, data}, {request, response}, run_id, previous) do
    bytes = (response.body || "") <> data

    if byte_size(bytes) <= @limit do
      case latest_status(bytes, run_id, previous) do
        nil ->
          {:cont, {request, %{response | body: bytes}}}

        status ->
          {:halt, {request, %{response | body: status}}}
      end
    else
      {:halt, {request, %{response | body: nil}}}
    end
  end

  defp latest_status(bytes, run_id, previous) do
    bytes
    |> :binary.split(@boundary, [:global])
    |> Enum.drop(-1)
    |> Enum.reverse()
    |> Enum.find_value(&status(&1, run_id, previous))
  end

  defp status(block, run_id, previous) do
    with %{event: event, data: data} <- List.first(SSE.parse(block)),
         true <- event in ["status", "result"],
         {:ok, %{"runId" => ^run_id, "status" => status}} <- Jason.decode(data),
         true <- Client.run_status?(status),
         cursor when is_binary(cursor) and cursor != previous <- event_id(block),
         true <- cursor?(cursor) do
      %{cursor: cursor, status: status}
    else
      _ -> nil
    end
  end

  defp event_id(block) do
    block
    |> :binary.split(["\r\n", "\n"], [:global])
    |> Enum.find_value(fn
      "id: " <> cursor -> cursor
      "id:" <> cursor -> cursor
      _ -> nil
    end)
  end
end
