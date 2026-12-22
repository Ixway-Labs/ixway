defmodule Ixway.Gateway.UsagePolicy do
  @moduledoc """
  Optional deployment-owned, local admission for measured usage.

  Implementations must make admission decisions without database or network I/O.
  The authenticated key and server-generated request ID establish custody; client
  attribution headers never do. A permit is bounded, payload-free JSON carried to
  the durable usage receipt. It is not a measurement or permission to charge.

  A configured implementation failing or returning an invalid result refuses the
  request. Standalone deployments need no implementation. Release is called when
  execution returns, including errors; implementations must keep uncertain or
  dispatched reservations until their durable settlement arrives.

  A deployment may additionally implement `c:commit_dispatch/2`. It runs after
  local reservation and must commit any required dispatch custody before returning
  `:ok`. Failure or an uncertain result refuses downstream execution. This is an
  explicit durability boundary, separate from the I/O-free reservation callback;
  the deployment owns its storage, fencing, latency and recovery policy. Core
  performs no database or network operation here. A committed permit can still
  represent uncertain work if the process dies before execution begins.
  """

  alias Ixway.Management.Canonical

  @doc "Reserves local usage against the authenticated request and returns a bounded receipt permit."
  @callback reserve(map()) :: {:ok, map()} | {:error, atom()}

  @doc "Ends execution while preserving any reservation that still needs durable settlement."
  @callback release(map()) :: :ok

  @doc "Reports payload-free policy state for authenticated management reads."
  @callback status() :: map() | nil
  @optional_callbacks status: 0

  @doc "Handles a management operation using the supplied deployment context."
  @callback management(String.t(), map()) :: {:ok, map()} | {:error, atom()}

  @doc "Confirms dispatch custody before the gateway can send the reserved request."
  @callback commit_dispatch(request :: map(), permit :: map()) :: :ok | {:error, term()}
  @optional_callbacks commit_dispatch: 2

  @doc "Confirms that outstanding deployment custody drained within the allotted milliseconds."
  @callback drain(timeout_ms :: non_neg_integer()) :: :ok | {:ok, map()} | {:error, term()}
  @optional_callbacks drain: 1

  @doc "Drains deployment custody off the request path; an unsupported configured policy cannot attest completion."
  @spec drain(timeout_ms :: non_neg_integer()) :: :ok | {:error, atom()}
  def drain(timeout_ms), do: drain_provider(provider(), timeout_ms)

  defp drain_provider(nil, _timeout_ms), do: :ok

  defp drain_provider(module, timeout_ms) do
    if function_exported?(module, :drain, 1),
      do: confirm_drain(module.drain(timeout_ms)),
      else: {:error, :usage_policy_drain_unsupported}
  end

  defp confirm_drain(:ok), do: :ok
  defp confirm_drain({:ok, proof}) when is_map(proof), do: :ok
  defp confirm_drain(_), do: {:error, :usage_policy_unconfirmed}

  @doc "Returns the configured deployment policy, or nil for standalone admission."
  @spec provider() :: module() | nil
  def provider, do: Application.get_env(:ixway, __MODULE__, [])[:provider]

  @doc "The supported pre-execution custody boundary, independent of the configured provider."
  @spec dispatch_custody_version() :: pos_integer()
  def dispatch_custody_version, do: 1

  @doc "Bounded payload-free provider state for the authenticated management collector."
  @spec status() :: map() | nil
  def status do
    module = provider()

    if module && function_exported?(module, :status, 0) do
      state = module.status()
      if is_map(state) && byte_size(Canonical.encode(state)) <= 16_384, do: state
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc "Runs the callback after any required custody commitment and releases the permit on exit."
  @spec run(map(), (map() -> term())) :: {:ok, term()} | {:error, atom()}
  def run(context, function) do
    case provider() do
      nil -> {:ok, function.(context)}
      module -> run(module, context, function)
    end
  end

  defp run(module, context, function) do
    request = %{
      request_id: context.request_id,
      key_id: context.key.id,
      user_id: context.key.owner_user_id || context.key.service_custodian_user_id,
      custody_kind: context.key.custody_kind,
      application_id: context.key.application_id,
      internal: not is_nil(context.key.role),
      requested_at: context.requested_at,
      input_bytes: byte_size(context.raw_body),
      output_cap: context.output_cap,
      kind: context.kind
    }

    case reserve(module, request) do
      {:ok, permit} ->
        try do
          with :ok <- commit_dispatch(module, request, permit) do
            {:ok, function.(Map.put(context, :usage_permit, permit))}
          end
        after
          release(module, permit)
        end

      error ->
        error
    end
  end

  defp commit_dispatch(module, request, permit) do
    result =
      if function_exported?(module, :commit_dispatch, 2),
        do: module.commit_dispatch(request, permit),
        else: :ok

    if result == :ok, do: :ok, else: {:error, :usage_policy_unavailable}
  rescue
    _ -> {:error, :usage_policy_unavailable}
  catch
    :exit, _ -> {:error, :usage_policy_unavailable}
  end

  defp reserve(module, request) do
    case module.reserve(request) do
      {:ok, permit} when is_map(permit) ->
        if byte_size(Canonical.encode(permit)) <= 2048,
          do: {:ok, permit},
          else: {:error, :usage_policy_unavailable}

      {:error, reason}
      when reason in [
             :allowance_exhausted,
             :user_limit_reached,
             :overage_limit_reached,
             :seat_required,
             :usage_policy_unavailable,
             :request_limit_required
           ] ->
        {:error, reason}

      _ ->
        {:error, :usage_policy_unavailable}
    end
  rescue
    _ -> {:error, :usage_policy_unavailable}
  catch
    :exit, _ -> {:error, :usage_policy_unavailable}
  end

  defp release(module, permit) do
    module.release(permit)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
