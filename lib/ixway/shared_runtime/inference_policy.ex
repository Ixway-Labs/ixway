defmodule Ixway.SharedRuntime.InferencePolicy do
  @moduledoc """
  A projected, explicit text-chat route and spend allocation for one native key.
  The database issues a new route ID on every policy edit. The local check
  precedes worker admission. The worker serializes the reservation across boots.
  """

  @enforce_keys [
    :id,
    :backend,
    :model,
    :origin,
    :credential_ref,
    :input_rate,
    :output_rate,
    :max_output,
    :available,
    :calls,
    :tokens,
    :custody
  ]
  @derive {Inspect, except: [:origin, :credential_ref]}
  defstruct @enforce_keys
  @type t :: %__MODULE__{}

  @doc "Stable ledger UUID for this tenant and public idempotency key, across boots and storage eras."
  @spec request_id(tenant :: Ecto.UUID.t(), idempotency_key :: Ecto.UUID.t()) :: Ecto.UUID.t()
  def request_id(tenant, idempotency_key) do
    # UUIDv8 uses a SHA-256 domain and two fixed-width UUIDs. Existing ledger
    # foreign keys require globally unique IDs even for identical client keys.
    <<high::48, _::4, middle::12, _::2, low::62, _::binary>> =
      :crypto.hash(:sha256, [
        "ixway/shared-inference/v1",
        Ecto.UUID.dump!(tenant),
        Ecto.UUID.dump!(idempotency_key)
      ])

    Ecto.UUID.load!(<<high::48, 8::4, middle::12, 2::2, low::62>>)
  end

  @doc false
  @spec storage(repo :: module(), lineage :: String.t()) :: :ok | {:error, :database_changed}
  def storage(repo, lineage) do
    case repo.query("SELECT ixway_scope.inference_lineage()", [], log: false) do
      {:ok, %{rows: [[^lineage]]}} when is_binary(lineage) -> :ok
      _ -> {:error, :database_changed}
    end
  end

  @doc false
  @spec read(repo :: module(), limit :: non_neg_integer()) ::
          {:ok, [[binary() | integer() | t()]]} | {:error, :authority_unavailable}
  def read(repo, limit) do
    case repo.query("SELECT * FROM ixway_scope.inference_snapshot($1)", [limit + 1], log: false) do
      {:ok, %{rows: rows}} when length(rows) <= limit -> {:ok, Enum.map(rows, &project/1)}
      _ -> {:error, :authority_unavailable}
    end
  end

  defp project([
         hash,
         key,
         project,
         version,
         id,
         backend,
         model,
         origin,
         ref,
         input,
         output,
         max_output,
         expires,
         available,
         calls,
         tokens,
         kind,
         subject,
         app,
         mode,
         generation
       ]) do
    route = %__MODULE__{
      id: id,
      backend: backend,
      model: model,
      origin: origin,
      credential_ref: ref,
      input_rate: input,
      output_rate: output,
      max_output: max_output,
      available: available,
      calls: calls,
      tokens: tokens,
      custody: %{
        kind: kind,
        subject: subject,
        app: app,
        mode: mode,
        generation: if(mode == "managed", do: generation)
      }
    }

    [hash, key, project, version, expires, route]
  end

  @doc "Checks model identity, output bounds and the projected allocation before dispatch."
  @spec admit(t(), String.t(), pos_integer(), pos_integer()) :: :ok | {:error, atom()}
  def admit(%__MODULE__{model: model} = route, model, bytes, output)
      when output <= route.max_output do
    estimate =
      Decimal.add(Decimal.mult(route.input_rate, bytes), Decimal.mult(route.output_rate, output))

    if Decimal.compare(estimate, route.available) != :gt and room?(route.calls, 1) and
         room?(route.tokens, bytes + output), do: :ok, else: {:error, :allowance_exhausted}
  end

  def admit(_, _, _, _), do: {:error, :route_denied}

  defp room?(nil, _), do: true
  defp room?(remaining, required), do: remaining >= required
end
