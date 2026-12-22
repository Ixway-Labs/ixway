defmodule IxwayWeb.ManagementController do
  @moduledoc "HTTP adapter for installation bindings, runtime management, authority and usage delivery."

  use IxwayWeb, :controller
  alias Ixway.Accounts.IdentityPolicy
  alias Ixway.Management
  alias Ixway.Security.Bearer
  alias IxwayWeb.{ErrorEnvelope, FailureBudget}
  plug :transport
  # The composed tenant route authenticates through the shared-runtime adapter
  # from precomputed state and never reads this installation's database, so it
  # takes no part in the database-backed failure budget.
  plug :throttle when action != :tenant_runtime_metrics

  @doc "Returns the management capabilities available to the presented credential."
  @spec capabilities(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def capabilities(conn, _params), do: reply(conn, Management.discover(bearer(conn)))

  @doc "Reads the installation's current runtime workload measurements."
  @spec runtime_metrics(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def runtime_metrics(conn, _params), do: reply(conn, Management.Runtime.metrics(bearer(conn)))

  @doc "Reads workload measurements for the authorized management scope."
  @spec scoped_runtime_metrics(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def scoped_runtime_metrics(conn, params),
    do: reply(conn, Management.Runtime.scoped_metrics(bearer(conn), params))

  @doc "Reads runtime measurements within the bound tenant context."
  @spec tenant_runtime_metrics(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def tenant_runtime_metrics(conn, params),
    do: reply(conn, Management.Runtime.tenant_metrics(params))

  @doc "Returns the current runtime incarnation and lifecycle state."
  @spec runtime(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def runtime(conn, _params), do: reply(conn, Management.Runtime.status(bearer(conn)))

  @doc "Reports readiness to complete a durable runtime drain."
  @spec runtime_durability(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def runtime_durability(conn, _params),
    do: reply(conn, Management.Runtime.durability(bearer(conn)))

  @doc "Begins a pre-stop drain for the named runtime incarnation."
  @spec drain_runtime(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def drain_runtime(conn, params), do: reply(conn, Management.Runtime.drain(bearer(conn), params))

  @doc "Issues the current challenge for a management authority update."
  @spec authority_challenge(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def authority_challenge(conn, _params),
    do: reply(conn, Management.Authority.challenge(bearer(conn)))

  @doc "Applies a checked authority publication to this installation."
  @spec publish_authority(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def publish_authority(conn, params),
    do: reply(conn, Management.Authority.publish(bearer(conn), params))

  @doc "Stages the supplied authority manifest for later publication."
  @spec stage_authority_manifest(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def stage_authority_manifest(conn, params),
    do: reply(conn, Management.AuthorityManifest.stage(bearer(conn), params))

  @doc "Discards a staged authority manifest."
  @spec discard_authority_manifest(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def discard_authority_manifest(conn, params),
    do: reply(conn, Management.AuthorityManifest.discard(bearer(conn), params))

  @doc "Publishes authority from a verified staged manifest."
  @spec publish_authority_manifest(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def publish_authority_manifest(conn, params),
    do: reply(conn, Management.Authority.publish_manifest(bearer(conn), params))

  @doc "Binds the installation using its bootstrap authority."
  @spec bootstrap(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def bootstrap(conn, params), do: reply(conn, Management.bind(bearer(conn), params))

  @doc "Registers an external identity under deployment authority."
  @spec bind_identity(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def bind_identity(conn, params),
    do: reply(conn, Management.Directory.bind(bearer(conn), params))

  @doc "Revokes the selected external identity binding."
  @spec revoke_identity(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def revoke_identity(conn, params),
    do: reply(conn, Management.Directory.revoke(bearer(conn), params))

  @doc "Applies deployment-owned identity policy."
  @spec identity_policy(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def identity_policy(conn, params),
    do: reply(conn, IdentityPolicy.configure(bearer(conn), params))

  @doc "Lists pending usage receipts for delivery."
  @spec usage_receipts(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def usage_receipts(conn, _), do: reply(conn, Management.Usage.pending(bearer(conn)))

  @doc "Acknowledges delivery of the selected usage receipts."
  @spec usage_acknowledge(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def usage_acknowledge(conn, params),
    do: reply(conn, Management.Usage.acknowledge(bearer(conn), params))

  @doc "Applies a management change to usage delivery."
  @spec usage_control(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def usage_control(conn, params), do: reply(conn, Management.Usage.control(bearer(conn), params))

  @doc "Looks up the current state of a management operation."
  @spec operation(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def operation(conn, %{"id" => id}), do: reply(conn, Management.operation(bearer(conn), id))

  defp transport(conn, _opts) do
    encrypted? = conn.private[:ixway_management_transport] == :https

    if encrypted? or (action_name(conn) != :tenant_runtime_metrics and loopback_fixture?(conn)) do
      put_resp_header(conn, "cache-control", "no-store")
    else
      conn
      |> ErrorEnvelope.reply(:forbidden, "Use TLS for the management API.", %{
        reason: "tls_required"
      })
      |> halt()
    end
  end

  # Cleartext is only a loopback test/development fixture, compiled out of prod.
  if Mix.env() in [:test, :dev] do
    defp loopback_fixture?(conn),
      do: conn.remote_ip in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]
  else
    defp loopback_fixture?(_conn), do: false
  end

  defp bearer(conn), do: conn |> get_req_header("authorization") |> Bearer.single()

  # Unauthenticated management requests are budgeted per client source.
  # An exhausted source is refused before identity is read or a token verified.
  defp throttle(conn, _opts) do
    if FailureBudget.exhausted?(conn, :management_failure),
      do: FailureBudget.refuse(conn, :management_failure),
      else: conn
  end

  defp reply(conn, {:ok, result}), do: json(conn, result)

  defp reply(conn, {:error, :unauthenticated} = error) do
    if action_name(conn) == :tenant_runtime_metrics,
      do: reply_error(conn, error),
      else: conn |> FailureBudget.record_failure(:management_failure) |> reply_error(error)
  end

  defp reply(conn, error), do: reply_error(conn, error)

  defp reply_error(conn, {:error, reason}) do
    {type, message} =
      case reason do
        :runtime_metrics_unavailable ->
          {:unavailable, "A fresh runtime workload window is unavailable."}

        :disabled ->
          {:not_found, "This installation has no management API."}

        :not_found ->
          {:not_found, "No receipt exists for this operation."}

        :unauthenticated ->
          {:unauthorized, "Supply a current management credential."}

        reason when reason in [:invalid_input, :invalid_trust] ->
          {:invalid_request, "Check the management request against its versioned contract."}

        :idempotency_conflict ->
          {:idempotency_conflict, "The operation ID already names a different request."}

        _ ->
          {:conflict, "Reconcile the installation state before retrying this operation."}
      end

    ErrorEnvelope.reply(conn, type, message, %{reason: reason})
  end
end
