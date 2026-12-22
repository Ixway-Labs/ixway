defmodule Ixway.Operability.Webhooks do
  @moduledoc """
  Durable threshold-crossing outbox.

  The unique database key creates one event per crossing. Delivery carries the
  event UUID as `Idempotency-Key`; retries are at-least-once transport with an
  effective exactly-once contract for receivers that honor that key.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key
  alias Ixway.Operability.{WebhookDelivery, WebhookEndpoint, WebhookWorker}
  alias Ixway.Repo

  @doc "Validates and stores a destination for threshold crossings."
  @spec create_endpoint(map()) ::
          {:ok, WebhookEndpoint.t()} | {:error, Ecto.Changeset.t() | :managed_operation}
  def create_endpoint(attrs) do
    with :ok <- Ixway.ManagedPolicy.deployment_control(),
         do: Repo.insert(WebhookEndpoint.changeset(%WebhookEndpoint{}, attrs))
  end

  @doc """
  The endpoints a crossing is recorded for.

  Read once per settled batch by the caller rather than once per crossing:
  the settlement writer is one process per node, and a read per limited
  request — up to three, for a budget and both rate limits — sat on its
  ceiling.
  """
  @spec enabled_endpoints() :: [WebhookEndpoint.t()]
  def enabled_endpoints do
    if Ixway.ManagedPolicy.managed?(),
      do: [],
      else: Repo.all(from e in WebhookEndpoint, where: e.enabled)
  end

  @doc "Records a crossing of each of `endpoints`' thresholds that `current` has reached."
  @spec crossings(
          endpoints :: [WebhookEndpoint.t()],
          key :: Key.t(),
          kind :: String.t(),
          window :: String.t(),
          current :: non_neg_integer(),
          limit :: pos_integer() | nil
        ) :: :ok
  def crossings([_ | _] = endpoints, %Key{} = key, kind, window, current, limit)
      when is_integer(current) and is_integer(limit) and limit > 0 do
    percent = div(current * 100, limit)

    for endpoint <- endpoints,
        threshold <- endpoint.thresholds,
        percent >= threshold do
      insert_crossing(endpoint, key, kind, window, threshold, current, limit)
    end

    :ok
  end

  def crossings(_endpoints, _key, _kind, _window, _current, _limit), do: :ok

  defp insert_crossing(endpoint, key, kind, window, threshold, current, limit) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now(:second)

    payload = %{
      "event" => "ixway.threshold.crossed",
      "event_id" => id,
      "kind" => kind,
      "key" => %{"id" => key.id, "name" => key.name},
      "window" => window,
      "threshold_percent" => threshold,
      "current" => current,
      "limit" => limit
    }

    row = %{
      id: id,
      webhook_endpoint_id: endpoint.id,
      virtual_key_id: key.id,
      kind: kind,
      window: window,
      threshold: threshold,
      payload: payload,
      attempts: 0,
      inserted_at: now,
      updated_at: now
    }

    Repo.transaction(fn ->
      case Repo.insert_all(WebhookDelivery, [row],
             on_conflict: :nothing,
             conflict_target: [
               :webhook_endpoint_id,
               :virtual_key_id,
               :kind,
               :window,
               :threshold
             ]
           ) do
        {1, _} -> Oban.insert!(WebhookWorker.new(%{"delivery_id" => id}))
        {0, _} -> :duplicate
      end
    end)
  end
end
