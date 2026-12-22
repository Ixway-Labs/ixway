defmodule Ixway.Management.Usage do
  @moduledoc "Installation-scoped delivery and optional local usage-policy control."
  alias Ixway.Gateway.UsagePolicy
  alias Ixway.{Management, Repo}
  alias Ixway.Management.Assertion
  alias Ixway.Observe.UsageReceipts

  @doc "Reads outstanding usage receipts under the caller’s installation authority."
  @spec pending(String.t()) :: {:ok, map()} | {:error, atom()}
  def pending(token) do
    with {:ok, _} <- Management.preflight(token, "usage:read") do
      pending_locked(token)
    end
  end

  defp pending_locked(token) do
    Repo.transact(fn ->
      Ixway.Installation.lock!()

      with {:ok, identity} <- Management.identity(),
           {:ok, _} <- Assertion.verify(token, identity, "usage:read") do
        {:ok,
         %{
           "installation_id" => identity.id,
           "receipts" => UsageReceipts.pending(),
           "policy" => UsagePolicy.status()
         }}
      end
    end)
  end

  @doc "Records delivery of the specified usage receipts as an idempotent management operation."
  @spec acknowledge(String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def acknowledge(token, %{"operation_id" => op, "receipts" => receipts} = payload)
      when map_size(payload) == 2 do
    Management.command(token, "usage:write", "usage.acknowledge", payload, fn _, _ ->
      with :ok <- UsageReceipts.acknowledge(receipts) do
        {:ok, %{"operation_id" => op, "status" => "committed"}}
      end
    end)
  end

  def acknowledge(_, _), do: {:error, :invalid_input}

  @doc "Routes an authorized usage-policy action to the configured local provider."
  @spec control(String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def control(token, %{"operation_id" => op, "action" => action, "data" => data} = payload)
      when map_size(payload) == 3 and is_binary(action) and is_map(data) do
    Management.command(token, "usage:write", "usage.control", payload, fn _, _ ->
      with {:ok, result} <- manage(UsagePolicy.provider(), action, data) do
        {:ok, %{"operation_id" => op, "status" => "committed", "data" => result}}
      end
    end)
  end

  def control(_, _), do: {:error, :invalid_input}

  defp manage(nil, _, _), do: {:error, :disabled}
  defp manage(module, action, data), do: module.management(action, data)
end
