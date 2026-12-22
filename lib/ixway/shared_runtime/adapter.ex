defmodule Ixway.SharedRuntime.Adapter do
  @moduledoc """
  Experimental interface for a trusted, compiled deployment adapter.

  The adapter verifies transport identity, audience, and the assignment fence
  before resolving a context. Resolve and validate must use bounded local
  authority for any context intended for gateway admission. A destination hint
  alone does not authenticate the transport. The adapter must validate every
  context field against its proof and current authority. A context struct is
  unsigned data until that check succeeds.

  Compositions supply the module explicitly from trusted code. Installed read
  and inference listeners select their topology and verify their storage roles
  independently. Managed inference additionally resolves
  `{:managed_key_eligibility, ingress, key_id, actor}` for the
  `:managed_key_eligibility` purpose. Verify the original boot's current
  external security and inference permission and the member's generation for
  a delegated key. Validate its original expiry and revocation on delivery.
  """

  alias Ixway.SharedRuntime.Context

  @callback contract_version() :: 1

  @callback resolve(evidence :: term(), purpose :: Context.purpose()) ::
              {:ok, Context.t()} | {:error, :unauthenticated}

  @callback validate(context :: Context.t()) :: :ok | {:error, :unauthenticated}

  @doc """
  Return the opaque, short-lived SQL capability delegated for this binding and
  access mode. Deployments provision its digest through separate infrastructure
  authority. Keep the credential out of job args, diagnostics and logging.
  """
  @callback sql_credential(context :: Context.t(), access :: :read | :write) ::
              {:ok, String.t()} | {:error, :unauthenticated}
  @doc """
  Return a bearer secret from protected local custody for the verified provider
  context, immutable route revision and named credential. Bind it to the exact
  tenant, assignment, destination origin and original expiry. Used by the opt-in
  inference listener after it verifies the grant.
  """
  @callback provider_credential(
              Context.t(),
              route_id :: Ecto.UUID.t(),
              credential_ref :: String.t()
            ) ::
              {:ok, binary()} | {:error, :unauthenticated}
  @optional_callbacks provider_credential: 3
end
