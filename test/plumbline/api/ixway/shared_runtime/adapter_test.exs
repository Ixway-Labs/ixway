defmodule Plumbline.Api.Ixway.SharedRuntime.AdapterTest do
  use Plumbline.APICase, async: true

  public_api Ixway.SharedRuntime.Adapter do
    @callback contract_version() :: 1
    @callback provider_credential(
                Ixway.SharedRuntime.Context.t(),
                route_id :: Ecto.UUID.t(),
                credential_ref :: String.t()
              ) :: {:ok, binary()} | {:error, :unauthenticated}
    @optional_callbacks provider_credential: 3
    @callback resolve(evidence :: term(), purpose :: Ixway.SharedRuntime.Context.purpose()) ::
                {:ok, Ixway.SharedRuntime.Context.t()} | {:error, :unauthenticated}
    @callback sql_credential(context :: Ixway.SharedRuntime.Context.t(), access :: :read | :write) ::
                {:ok, String.t()} | {:error, :unauthenticated}
    @callback validate(context :: Ixway.SharedRuntime.Context.t()) ::
                :ok | {:error, :unauthenticated}
  end
end
