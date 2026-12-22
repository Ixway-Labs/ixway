defmodule Ixway.Batches.Native.Anthropic do
  @moduledoc "Anthropic Message Batches create, poll, cancel and bounded JSONL result projection."
  @behaviour Ixway.Batches.Native.Adapter
  alias Ixway.Batches.Native.HTTP

  @impl true
  def submit(config, requests, dispatch) do
    body = %{requests: Enum.map(requests, &%{custom_id: &1["custom_id"], params: &1["body"]})}

    dispatch.(fn -> create(config, body) end)
  end

  defp create(config, body) do
    with {:ok, data} <- HTTP.request(config, :post, "/v1/messages/batches", json: body),
         true <- HTTP.valid_id?(data["id"]) do
      {:ok, %{"provider_id" => data["id"]}}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :transport_outcome_unknown}
    end
  end

  @impl true
  def poll(config, remote) do
    path = "/v1/messages/batches/" <> remote["provider_id"]

    with {:ok, data} <- HTTP.request(config, :get, path) do
      if data["processing_status"] == "ended" do
        results(config, path)
      else
        {:pending, remote}
      end
    end
  end

  defp results(config, path) do
    with {:ok, bytes} <- HTTP.request(config, :get, path <> "/results", raw: true),
         {:ok, rows} <- HTTP.jsonl(bytes) do
      {:done, Enum.map(rows, &result/1)}
    end
  end

  @impl true
  def cancel(config, remote),
    do:
      HTTP.request(config, :post, "/v1/messages/batches/" <> remote["provider_id"] <> "/cancel",
        json: %{}
      )

  defp result(%{"custom_id" => id, "result" => %{"type" => "succeeded", "message" => body}}),
    do: %{"custom_id" => id, "state" => "completed", "status" => 200, "body" => body}

  defp result(%{"custom_id" => id, "result" => %{"type" => type} = result}) do
    state =
      case type do
        "canceled" -> "cancelled"
        "expired" -> "expired"
        _ -> "failed"
      end

    %{"custom_id" => id, "state" => state, "status" => 400, "body" => result}
  end

  defp result(_), do: %{}
end
