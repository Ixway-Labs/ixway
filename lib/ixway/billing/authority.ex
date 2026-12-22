defmodule Ixway.Billing.Authority do
  @moduledoc """
  Financial permissions resolved from deployment-owned grants, never form fields.

  The scope is an existing project ID. This is a narrow integration seam for the
  future account authorization system, not a replacement for dashboard AuthZ.
  Hosted approvers must be explicitly granted for that scope; the generic admin
  token carries no financial authority unless its service identity is granted.
  """
  @actions ~w(view propose customer_approve platform_approve activate retire)

  @doc "Reports whether the deployment uses hosted financial governance."
  @spec hosted?() :: boolean()
  def hosted?, do: config()[:mode] == :hosted

  @doc "Formats the user identifier used in deployment grants."
  @spec user(binary()) :: String.t()
  def user(id), do: "user:" <> id

  @doc "Lists the financial actions recognized by the grant checker."
  @spec actions() :: [String.t()]
  def actions, do: @actions

  @doc "Returns permission or a forbidden result for the actor, financial scope and action."
  @spec authorize(term(), String.t(), String.t()) :: :ok | {:error, :forbidden}
  def authorize(actor, scope, action) do
    if allowed?(actor, scope, action), do: :ok, else: {:error, :forbidden}
  end

  @doc "Checks recognized actions, requiring a scope-specific grant in hosted mode."
  @spec allowed?(term(), String.t(), String.t()) :: boolean()
  def allowed?(actor, scope, action) when is_binary(actor) and is_binary(scope) do
    action in @actions and
      (not hosted?() or action in (get_in(config()[:grants] || %{}, [scope, actor]) || []))
  end

  def allowed?(_, _, _), do: false

  @doc "Lists the financial scopes accessible to the actor."
  @spec scopes(term()) :: [String.t()]
  def scopes(actor) do
    (config()[:grants] || %{})
    |> Enum.filter(fn {scope, _} -> allowed?(actor, scope, "view") end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @doc "Hosted deployments accept price changes only through approved documents."
  @spec legacy_write() :: :ok | {:error, :managed_pricing}
  def legacy_write, do: if(hosted?(), do: {:error, :managed_pricing}, else: :ok)

  @doc "Checks whether a direct setting write may change pricing under the deployment’s governance mode."
  @spec setting_write(String.t()) :: :ok | {:error, :managed_pricing}
  def setting_write("pricing.tariffs"), do: legacy_write()
  def setting_write(_), do: :ok

  defp config, do: Application.get_env(:ixway, __MODULE__, [])
end
