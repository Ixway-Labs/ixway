defmodule Ixway.SharedRuntime.Context do
  @moduledoc """
  Destination and actor authority bound to a tenant assignment.

  Recheck the original context when entering a process or delivering a result.
  Pass it explicitly to another process, and enter there with the trusted
  adapter. The process scope has no default, acquires no SQL connection and
  restores the previous authority even when a callback raises, throws or exits.
  """

  @enforce_keys [
    :cell_id,
    :boot_id,
    :assignment_id,
    :tenant_id,
    :storage_era,
    :authority_epoch,
    :placement_generation,
    :audience,
    :actor,
    :purpose,
    :expires_at,
    :proof
  ]
  @derive {Inspect, except: [:proof]}
  defstruct @enforce_keys

  @type purpose :: atom()
  @type actor :: {kind :: atom(), id :: String.t(), revision :: non_neg_integer()}
  @type t :: %__MODULE__{
          cell_id: Ecto.UUID.t(),
          boot_id: Ecto.UUID.t(),
          assignment_id: Ecto.UUID.t(),
          tenant_id: Ecto.UUID.t(),
          storage_era: pos_integer(),
          authority_epoch: non_neg_integer(),
          placement_generation: pos_integer(),
          audience: String.t(),
          actor: actor(),
          purpose: purpose(),
          expires_at: pos_integer(),
          proof: term()
        }
  @type refusal :: :unsupported_adapter | :unauthenticated | :context_conflict
  @type scope_key ::
          {Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t(), pos_integer(),
           non_neg_integer(), pos_integer()}

  @max_lifetime_seconds 60
  @key {__MODULE__, :current}

  @doc "Resolves transport evidence for the requested purpose and validates the returned binding."
  @spec resolve(adapter :: module(), evidence :: term(), purpose :: purpose()) ::
          {:ok, t()} | {:error, refusal()}
  def resolve(adapter, evidence, purpose) do
    with :ok <- compatible(adapter),
         {:ok, %__MODULE__{purpose: ^purpose} = context} <- adapter.resolve(evidence, purpose),
         :ok <- validate(adapter, context) do
      {:ok, context}
    else
      {:error, :unsupported_adapter} = error -> error
      _ -> {:error, :unauthenticated}
    end
  end

  @doc "Checks lifetime, identity and assignment fences before asking the adapter to verify authority."
  @spec validate(adapter :: module(), context :: term()) :: :ok | {:error, refusal()}
  def validate(adapter, context) do
    with :ok <- compatible(adapter),
         true <- valid?(context),
         :ok <- adapter.validate(context) do
      :ok
    else
      {:error, :unsupported_adapter} = error -> error
      _ -> {:error, :unauthenticated}
    end
  end

  @doc "Runs a callback under a validated binding, rejecting conflicts and restoring the previous scope."
  @spec within(adapter :: module(), context :: t(), fun :: (-> result)) ::
          {:ok, result} | {:error, refusal()}
        when result: var
  def within(adapter, context, fun) when is_function(fun, 0) do
    binding = {adapter, context}
    previous = Process.get(@key)

    with :ok <- validate(adapter, context),
         :ok <- compatible_scope(previous, binding) do
      Process.put(@key, binding)

      try do
        {:ok, fun.()}
      after
        restore(previous)
      end
    end
  end

  @doc "Revalidates the process binding, refusing access when absent or expired."
  @spec current() :: {:ok, t()} | {:error, refusal()}
  def current do
    case Process.get(@key) do
      {adapter, context} ->
        with :ok <- validate(adapter, context), do: {:ok, context}

      nil ->
        {:error, :unauthenticated}
    end
  end

  @doc "Return current authority only when it was verified by the selected adapter."
  @spec current(module()) :: {:ok, t()} | {:error, refusal()}
  def current(adapter) do
    case Process.get(@key) do
      {^adapter, _context} -> current()
      _ -> {:error, :unauthenticated}
    end
  end

  @doc "Whether a tenant binding is installed, even if its authority has expired."
  @spec bound?() :: boolean()
  def bound?, do: not is_nil(Process.get(@key))

  @doc "The namespace for state owned by one assignment and its current fences."
  @spec scope_key(context :: t()) :: scope_key()
  def scope_key(%__MODULE__{} = context) do
    {context.cell_id, context.boot_id, context.assignment_id, context.tenant_id,
     context.storage_era, context.authority_epoch, context.placement_generation}
  end

  @doc false
  @spec compatible(adapter :: term()) :: :ok | {:error, :unsupported_adapter}
  def compatible(adapter) do
    if is_atom(adapter) and Code.ensure_loaded?(adapter) and
         function_exported?(adapter, :contract_version, 0) and
         function_exported?(adapter, :resolve, 2) and
         function_exported?(adapter, :validate, 1) and adapter.contract_version() == 1 do
      :ok
    else
      {:error, :unsupported_adapter}
    end
  end

  defp compatible_scope(nil, _binding), do: :ok
  defp compatible_scope(binding, binding), do: :ok
  defp compatible_scope(_previous, _binding), do: {:error, :context_conflict}

  defp restore(nil), do: Process.delete(@key)
  defp restore(binding), do: Process.put(@key, binding)

  defp valid?(%__MODULE__{} = context) do
    identities = [context.cell_id, context.boot_id, context.assignment_id, context.tenant_id]

    current_expiry?(context.expires_at) and Enum.all?(identities, &uuid?/1) and
      valid_fence?(context) and valid_text?(context.audience) and
      valid_kind?(context.purpose) and valid_actor?(context.actor) and not is_nil(context.proof)
  end

  defp valid?(_context), do: false

  defp valid_fence?(context) do
    is_integer(context.storage_era) and context.storage_era > 0 and
      is_integer(context.authority_epoch) and context.authority_epoch >= 0 and
      is_integer(context.placement_generation) and context.placement_generation > 0
  end

  defp current_expiry?(expiry) do
    now = System.system_time(:second)
    is_integer(expiry) and expiry in (now + 1)..(now + @max_lifetime_seconds)
  end

  defp valid_actor?({kind, id, revision}),
    do: valid_kind?(kind) and valid_text?(id) and is_integer(revision) and revision >= 0

  defp valid_actor?(_actor), do: false

  defp valid_kind?(kind), do: is_atom(kind) and not is_nil(kind)

  defp uuid?(id) when is_binary(id) and byte_size(id) == 36, do: Ecto.UUID.cast(id) == {:ok, id}
  defp uuid?(_id), do: false

  defp valid_text?(text), do: is_binary(text) and byte_size(text) in 1..512
end
