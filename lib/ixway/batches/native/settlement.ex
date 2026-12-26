defmodule Ixway.Batches.Native.Settlement do
  @moduledoc "Idempotent native-result settlement through the ordinary chained customer ledger."
  import Ecto.Query
  alias Ixway.Batches.{Cipher, Item}
  alias Ixway.Gateway.{Key, RoutingDecision}
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Repo

  @doc "Joins an item’s original request to its provider result for idempotent ledger settlement."
  @spec record(map(), Item.t(), map(), map()) :: :ok | {:error, atom()}
  def record(batch, item, config, result) do
    case Cipher.open(item.payload, item.id <> ":payload") do
      {:ok, request} -> record_request(batch, item, config, result, request)
      _ -> {:error, :payload_unavailable}
    end
  end

  defp record_request(batch, item, config, result, request) do
    key = Repo.get!(Key, batch.key_id)
    target = %{backend: config["backend"], model: request["body"]["model"]}

    dialect =
      case request["path"] do
        "/v1/messages" -> :anthropic
        "/v1/responses" -> :responses
        _ -> :openai_chat
      end

    stored? =
      dialect == :responses and request["body"]["store"] != false and
        not match?(%{"body" => %{"store" => false}}, result)

    envelope = %Envelope{
      key: key,
      auth_mode: :virtual_key,
      ingress_dialect: dialect,
      method: "POST",
      path: request["path"],
      requested_at: submitted_at(batch),
      completed_at: DateTime.utc_now(),
      request_ids: %{ours: item.id},
      session: %{id: "native_batch:" <> item.id, source: "client_header"},
      requested_model: target.model,
      resolved_model: target.model,
      backend_id: target.backend,
      request_body: Jason.encode!(request["body"]),
      response_body: Jason.encode!(result["body"]),
      request_headers: Map.to_list(config["headers"]),
      response_headers: [],
      stream: false,
      egress_path: :native_batch,
      relay: %{us: 0, chunks: 0, stored_reply: stored?},
      status: if(result["state"] == "completed", do: :ok, else: :upstream_error),
      http_status: result["status"],
      routing_decision: %RoutingDecision{
        requested_model: target.model,
        resolved_via: :explicit,
        candidates: [target],
        selected: target,
        feature_values:
          Map.merge(
            %{native_batch: Map.take(config, ~w(adapter price_multiplier source_ref))},
            if(dialect == :responses and not stored?, do: %{responses_store: false}, else: %{})
          )
      }
    }

    # Enter through the producer so accepted/settled progress stays balanced.
    # Direct Writer.commit would make future sync calls return before their rows exist.
    with :ok <- Observe.emit(envelope),
         :ok <- Observe.sync(),
         true <-
           Repo.exists?(from r in "gateway_requests", where: r.id == type(^item.id, :binary_id)) do
      :ok
    else
      _ -> {:error, :settlement_unavailable}
    end
  end

  defp submitted_at(batch) do
    case DateTime.from_iso8601(batch.execution["submitted_at"] || "") do
      {:ok, at, 0} -> at
      _ -> batch.inserted_at
    end
  end
end
