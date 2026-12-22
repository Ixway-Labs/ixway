defmodule Ixway.SharedRuntime.TestAdapter do
  @moduledoc false
  @behaviour Ixway.SharedRuntime.Adapter
  alias Ixway.SharedRuntime.Context

  @impl true
  def contract_version, do: 1

  @impl true
  def resolve({:verified_transport, %Context{purpose: purpose} = context}, purpose),
    do: {:ok, context}

  def resolve(_evidence, _purpose), do: {:error, :unauthenticated}

  @impl true
  def validate(%Context{proof: {signature, credentials}} = context) when is_binary(signature) do
    if Plug.Crypto.secure_compare(signature, sign(context, credentials)),
      do: :ok,
      else: {:error, :unauthenticated}
  end

  def validate(_context), do: {:error, :unauthenticated}

  @impl true
  def sql_credential(%Context{proof: {_signature, credentials}}, access) do
    case Map.fetch(credentials, access) do
      {:ok, credential} -> {:ok, credential}
      :error -> {:error, :unauthenticated}
    end
  end

  def issue(fields \\ %{}, credentials \\ %{}) do
    defaults = %{
      cell_id: Ecto.UUID.generate(),
      boot_id: Ecto.UUID.generate(),
      assignment_id: Ecto.UUID.generate(),
      tenant_id: Ecto.UUID.generate(),
      storage_era: 1,
      authority_epoch: 1,
      placement_generation: 1,
      audience: "https://tenant.example.test",
      actor: {:system, "fixture", 1},
      purpose: :fixture,
      expires_at: System.system_time(:second) + 60,
      proof: nil
    }

    context = struct!(Context, Map.merge(defaults, fields))
    %{context | proof: {sign(context, credentials), credentials}}
  end

  defp sign(context, credentials) do
    message = :erlang.term_to_binary({%{context | proof: nil}, credentials}, [:deterministic])
    :crypto.mac(:hmac, :sha256, "public-test-adapter-only", message)
  end
end
