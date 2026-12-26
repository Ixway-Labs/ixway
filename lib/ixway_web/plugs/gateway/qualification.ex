defmodule IxwayWeb.Plugs.Gateway.Qualification do
  @moduledoc """
  Binds local qualification to the code and wire headers used for dispatch.

  The same revision is used at review, approval, planning and the final
  authority check after waiting for a slot.
  """

  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Qualification.Contract
  alias Ixway.Gateway.Qualification.Eligibility
  alias Ixway.Gateway.Qualification.Work
  alias Ixway.Gateway.RoutingDecision
  alias IxwayWeb.Plugs.Gateway
  alias IxwayWeb.Plugs.Gateway.Ingress

  # Keep review, trial and dispatch bound to the same complete treatment.
  @stages [
    Gateway,
    Gateway.Attempts,
    Gateway.Cache,
    Gateway.Ingress,
    Gateway.Qualification,
    Gateway.Reservation,
    Gateway.Response,
    Gateway.StoredOwnership,
    Gateway.Upstream
  ]

  @doc "Identifies this build of the plug and its request-handling stages."
  @spec revision() :: String.t()
  def revision do
    Contract.digest(Enum.map(@stages, &{&1, &1.module_info(:md5)}))
  end

  @doc "Distinguishes changed qualification from a physical resource refusal before attempting a target."
  @spec check_attempt(
          context :: map(),
          backend :: Backend.t(),
          target :: RoutingDecision.target()
        ) :: :ok | {:error, {:physical_resource | :qualification_changed, atom()}}
  def check_attempt(context, backend, target) do
    case recheck(context, backend, target) do
      :ok ->
        case Work.check(backend, context) do
          :ok -> :ok
          {:error, reason} -> {:error, {:physical_resource, reason}}
        end

      {:error, reason} ->
        {:error, {:qualification_changed, reason}}
    end
  end

  @doc "Revalidates a qualified request against the current grant immediately before fulfillment."
  @spec recheck(context :: map(), backend :: Backend.t(), target :: RoutingDecision.target()) ::
          :ok | {:error, atom()}
  def recheck(%{key: %{status: "qualified"}} = context, backend, target),
    do: Eligibility.recheck(context, backend, target, environment(context.conn))

  def recheck(_context, _backend, _target), do: :ok

  @doc "Captures the code revision, protocol headers and trial nonce for this request."
  @spec environment(conn :: Plug.Conn.t()) :: map()
  def environment(conn) do
    %{
      gateway_revision: revision(),
      protocol_headers: protocol_headers(conn),
      trial_nonce: Ingress.first_header(conn, ["x-ixway-trial-attempt"])
    }
  end

  # Qualified workflows forward only this frozen protocol surface. SDK tracing
  # and arbitrary upstream behavior switches are outside the qualified treatment.
  @doc "Restricts qualified requests to the frozen, sorted protocol headers."
  @spec protocol_headers(conn :: Plug.Conn.t()) :: [{String.t(), String.t()}]
  def protocol_headers(conn) do
    names = ~w(content-type accept anthropic-version anthropic-beta openai-beta)

    (Enum.filter(conn.req_headers, fn {name, _value} -> name in names end) ++
       [{"accept-encoding", "identity"}])
    |> Enum.sort()
  end
end
