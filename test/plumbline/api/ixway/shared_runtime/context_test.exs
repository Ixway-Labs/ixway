defmodule Plumbline.Api.Ixway.SharedRuntime.ContextTest do
  use Plumbline.APICase, async: true

  public_api Ixway.SharedRuntime.Context do
    @struct [
      actor: :required,
      assignment_id: :required,
      audience: :required,
      authority_epoch: :required,
      boot_id: :required,
      cell_id: :required,
      expires_at: :required,
      placement_generation: :required,
      proof: :required,
      purpose: :required,
      storage_era: :required,
      tenant_id: :required
    ]
    @type actor() :: {kind :: atom(), id :: String.t(), revision :: non_neg_integer()}
    @type purpose() :: atom()
    @type refusal() :: :unsupported_adapter | :unauthenticated | :context_conflict
    @type scope_key() ::
            {Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t(), pos_integer(),
             non_neg_integer(), pos_integer()}
    @type t() :: %Ixway.SharedRuntime.Context{
            actor: actor(),
            assignment_id: Ecto.UUID.t(),
            audience: String.t(),
            authority_epoch: non_neg_integer(),
            boot_id: Ecto.UUID.t(),
            cell_id: Ecto.UUID.t(),
            expires_at: pos_integer(),
            placement_generation: pos_integer(),
            proof: term(),
            purpose: purpose(),
            storage_era: pos_integer(),
            tenant_id: Ecto.UUID.t()
          }
    @spec bound?() :: boolean()
    @spec current() :: {:ok, t()} | {:error, refusal()}
    @spec current(module()) :: {:ok, t()} | {:error, refusal()}
    @spec resolve(adapter :: module(), evidence :: term(), purpose :: purpose()) ::
            {:ok, t()} | {:error, refusal()}
    @spec scope_key(context :: t()) :: scope_key()
    @spec validate(adapter :: module(), context :: term()) :: :ok | {:error, refusal()}
    @spec within(adapter :: module(), context :: t(), fun :: (-> result)) ::
            {:ok, result} | {:error, refusal()}
          when result: var
  end
end
