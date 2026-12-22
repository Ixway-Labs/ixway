defmodule Ixway.Batches.Native.OpenAI do
  @moduledoc "OpenAI file-backed Batch API, including partial output and error files."
  @behaviour Ixway.Batches.Native.Adapter
  alias Ixway.Batches.Native.HTTP

  @impl true
  def submit(config, requests, dispatch) do
    lines =
      Enum.map_join(requests, "\n", fn r ->
        Jason.encode!(%{
          custom_id: r["custom_id"],
          method: "POST",
          url: r["path"],
          body: r["body"]
        })
      end)

    boundary = "ixway" <> Base.encode16(:crypto.strong_rand_bytes(12))

    body =
      [
        "--",
        boundary,
        "\r\nContent-Disposition: form-data; name=\"purpose\"\r\n\r\nbatch\r\n--",
        boundary,
        "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"batch.jsonl\"\r\nContent-Type: application/jsonl\r\n\r\n",
        lines,
        "\n\r\n--",
        boundary,
        "--\r\n"
      ]
      |> IO.iodata_to_binary()

    with {:ok, %{"input_file_id" => file}} <- dispatch.(fn -> upload(config, body, boundary) end) do
      dispatch.(fn -> create(config, file, hd(requests)["path"]) end)
    end
  end

  defp upload(config, body, boundary) do
    with {:ok, file} <-
           HTTP.request(config, :post, "/v1/files",
             body: body,
             headers:
               HTTP.headers(config) ++
                 [{"content-type", "multipart/form-data; boundary=" <> boundary}]
           ),
         true <- HTTP.valid_id?(file["id"]) do
      {:ok, %{"input_file_id" => file["id"]}}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :transport_outcome_unknown}
    end
  end

  defp create(config, file, path) do
    result =
      HTTP.request(config, :post, "/v1/batches",
        json: %{
          input_file_id: file,
          endpoint: path,
          completion_window: "24h"
        }
      )

    case result do
      {:ok, %{"id" => id}} ->
        if HTTP.valid_id?(id),
          do: {:ok, %{"provider_id" => id, "input_file_id" => file}},
          else: {:error, :transport_outcome_unknown}

      {:error, :provider_rejected} = rejection ->
        rejection

      _ ->
        {:error, :transport_outcome_unknown}
    end
  end

  @impl true
  def poll(config, remote) do
    with {:ok, data} <- HTTP.request(config, :get, "/v1/batches/" <> remote["provider_id"]) do
      if data["status"] in ~w(completed failed expired cancelled) do
        files = Enum.filter([data["output_file_id"], data["error_file_id"]], &is_binary/1)
        results(config, files)
      else
        {:pending, remote}
      end
    end
  end

  @impl true
  def cancel(config, remote),
    do:
      HTTP.request(config, :post, "/v1/batches/" <> remote["provider_id"] <> "/cancel", json: %{})

  defp results(config, files) do
    Enum.reduce_while(files, {:done, []}, fn file, {:done, acc} ->
      with true <- HTTP.valid_id?(file),
           {:ok, bytes} <-
             HTTP.request(config, :get, "/v1/files/" <> file <> "/content", raw: true),
           {:ok, rows} <- HTTP.jsonl(bytes) do
        {:cont, {:done, Enum.map(rows, &result/1) ++ acc}}
      else
        _ -> {:halt, {:error, :invalid_results}}
      end
    end)
  end

  defp result(%{"custom_id" => id, "response" => %{"status_code" => status, "body" => body}})
       when is_integer(status),
       do: %{
         "custom_id" => id,
         "state" => if(status in 200..299, do: "completed", else: "failed"),
         "status" => status,
         "body" => body
       }

  defp result(%{"custom_id" => id, "error" => error}),
    do: %{"custom_id" => id, "state" => "failed", "status" => 400, "body" => %{"error" => error}}

  defp result(_), do: %{}
end
