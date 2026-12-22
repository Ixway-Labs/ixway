defmodule Ixway.Operability.WebhookWorker do
  @moduledoc """
  Delivers one durable threshold event with a stable idempotency key.

  With a resolvable secret, each attempt carries two signatures. The original
  `x-ixway-signature` covers the body only. `x-ixway-signature-v2` is
  `t=<unix seconds>,sha256=<hex>` over `"<t>.<body>"`, signed at send time, so a
  receiver can refuse a captured delivery replayed outside its tolerance.
  """
  use Oban.Worker, queue: :default, max_attempts: 8

  import Ecto.Query

  alias Ixway.Operability.{WebhookDelivery, WebhookEndpoint, WebhookTransport}
  alias Ixway.Repo

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"delivery_id" => id}}) do
    case Ixway.ManagedPolicy.deployment_control() do
      :ok -> deliver(id)
      {:error, reason} -> {:cancel, reason}
    end
  end

  defp deliver(id) do
    case Repo.get(WebhookDelivery, id) do
      %WebhookDelivery{delivered_at: nil} = delivery -> send_delivery(delivery)
      _ -> :ok
    end
  end

  defp send_delivery(delivery) do
    endpoint = Repo.get!(WebhookEndpoint, delivery.webhook_endpoint_id)

    case WebhookTransport.post(endpoint, delivery.id, delivery.payload) do
      {:ok, status} when status in 200..299 ->
        now = DateTime.utc_now(:second)

        Repo.update_all(from(d in WebhookDelivery, where: d.id == ^delivery.id),
          inc: [attempts: 1],
          set: [
            delivered_at: dynamic([d], coalesce(d.delivered_at, ^now)),
            last_error: nil,
            updated_at: now
          ]
        )

        :ok

      {:ok, status} ->
        fail(delivery, "HTTP #{status}")

      {:error, :transport} ->
        fail(delivery, "Transport failure")
    end
  end

  defp fail(delivery, reason) do
    {_, rows} =
      Repo.update_all(
        from(d in WebhookDelivery, where: d.id == ^delivery.id, select: d.delivered_at),
        inc: [attempts: 1],
        set: [
          last_error:
            dynamic(
              [d],
              fragment("CASE WHEN ? IS NULL THEN ?::text ELSE NULL END", d.delivered_at, ^reason)
            ),
          updated_at: DateTime.utc_now(:second)
        ]
      )

    if rows == [nil], do: {:error, reason}, else: :ok
  end
end
