defmodule Ixway.Operability.IntegrationChecks do
  @moduledoc """
  Standalone operator checks of configured outbound mail and threshold receivers.
  Probes carry synthetic content only. Their immediate results live on the
  operator's open page. Real threshold deliveries retain their durable receipts.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Mailer, ManagedPolicy, Repo}
  alias Ixway.Accounts.{AuthAttempts, Scope}
  alias Ixway.Operability.{WebhookDelivery, WebhookEndpoint, WebhookTransport}
  alias Ixway.Operator.MailerConfig

  @receipt_limit 25
  @endpoint_limit 50

  @doc "Returns authorized configuration and readiness information for outbound checks."
  @spec overview(caller :: Scope.t()) :: {:ok, map()} | {:error, :forbidden}
  def overview(caller) do
    with {:ok, _operator} <- operator(caller) do
      {:ok,
       %{
         mail_adapter: MailerConfig.current_adapter(),
         endpoints:
           Repo.all(
             from e in WebhookEndpoint,
               where: e.enabled,
               order_by: [asc: e.name, asc: e.id],
               limit: @endpoint_limit,
               select: %{id: e.id, name: e.name}
           ),
         receipts: recent_receipts()
       }}
    end
  end

  # Only these fields reach the LiveView. Historical transport errors can
  # contain destination details, so even an old row exposes only a category.
  defp recent_receipts do
    job =
      from j in Oban.Job,
        where: j.worker == ^Oban.Worker.to_string(Ixway.Operability.WebhookWorker),
        where:
          fragment(
            "? @> jsonb_build_object('delivery_id', ?::text)",
            j.args,
            parent_as(:delivery).id
          ),
        order_by: [desc: j.id],
        limit: 1,
        select: j.state

    Repo.all(
      from d in WebhookDelivery,
        as: :delivery,
        join: e in WebhookEndpoint,
        on: e.id == d.webhook_endpoint_id,
        order_by: [desc: d.inserted_at, desc: d.id],
        limit: @receipt_limit,
        select: %{
          id: d.id,
          endpoint: e.name,
          kind: d.kind,
          at: d.inserted_at,
          attempts: d.attempts,
          job_state: subquery(job),
          accepted_at: d.delivered_at,
          last_failure:
            fragment(
              """
              CASE WHEN ? IS NULL THEN NULL
                   WHEN ? ~ '^HTTP [1-5][0-9]{2}$' THEN ?
                   ELSE 'Transport failure' END
              """,
              d.last_error,
              d.last_error,
              d.last_error
            )
        }
    )
  end

  @doc "Sends an operator-requested test message through the configured mail path."
  @spec test_mail(caller :: Scope.t()) :: :accepted | {:error, atom()}
  def test_mail(caller) do
    with {:ok, %{user: user} = scope} <- operator(caller),
         :ok <- writable(),
         config = Application.fetch_env!(:ixway, Mailer),
         :ok <- external_mail(config[:adapter]),
         :ok <- verified(user),
         :ok <- reserve(scope, :mail) do
      deliver_mail(user.email, config)
    end
  end

  defp deliver_mail(address, config) do
    sender = Application.get_env(:ixway, :mailer_from, {"Ixway", "ixway@localhost"})

    email =
      Swoosh.Email.new()
      |> Swoosh.Email.to(address)
      |> Swoosh.Email.from(sender)
      |> Swoosh.Email.subject("Ixway mail delivery test")
      |> Swoosh.Email.text_body("You requested this test from your Ixway instance.")

    # Pin the chosen adapter for this send. A concurrent settings change must
    # never redirect a probe into the single-message operator mailbox.
    case Mailer.deliver(email, config) do
      {:ok, _metadata} -> :accepted
      {:error, {status, _body}} when status in 400..599 -> {:error, :rejected}
      {:error, _reason} -> {:error, :unconfirmed}
    end
  rescue
    # Some adapters raise on invalid sender/configuration or response JSON.
    # Keep transport details and message contents out of the receipt and logs.
    _error -> {:error, :unconfirmed}
  end

  @doc "Sends a synthetic threshold event to a configured receiver after checking access."
  @spec test_webhook(caller :: Scope.t(), endpoint_id :: term()) ::
          {:ok, map()} | {:error, atom()}
  def test_webhook(caller, endpoint_id) do
    with {:ok, scope} <- operator(caller),
         :ok <- writable(),
         {:ok, id} <- endpoint_id(endpoint_id),
         %WebhookEndpoint{} = endpoint <- Repo.get_by(WebhookEndpoint, id: id, enabled: true),
         :ok <- reserve(scope, :webhook) do
      event = Ecto.UUID.generate()
      payload = %{"event" => "ixway.webhook.test", "event_id" => event, "synthetic" => true}

      case WebhookTransport.post(endpoint, event, payload,
             finch: [request_timeout: 5_000, receive_timeout: 5_000, pool_timeout: 1_000]
           ) do
        {:ok, status} -> {:ok, %{id: event, endpoint: endpoint.name, status: status}}
        {:error, :transport} -> {:error, :unconfirmed}
      end
    else
      nil -> {:error, :unknown_endpoint}
      error -> error
    end
  end

  defp external_mail(adapter) do
    if MailerConfig.external_delivery?(adapter), do: :ok, else: {:error, :local_mail}
  end

  defp verified(%{confirmed_at: nil}), do: {:error, :unverified}
  defp verified(_user), do: :ok

  defp operator(caller) do
    with :ok <- ManagedPolicy.deployment_control(),
         %Scope{actor_type: :human} = current <- Access.current(caller),
         :ok <- Access.authorize(current, :operate_instance) do
      {:ok, current}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp writable, do: if(Commands.writable?(), do: :ok, else: {:error, :forbidden})

  defp reserve(scope, kind) do
    if AuthAttempts.allow?(:integration_probe, {scope.actor_id, kind}),
      do: :ok,
      else: {:error, :rate_limited}
  end

  defp endpoint_id(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :unknown_endpoint}
    end
  end
end
