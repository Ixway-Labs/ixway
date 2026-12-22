defmodule Ixway.Intelligence.ModelRoute do
  @moduledoc """
  Reads the eligible destinations of a legacy Intelligence model or profile
  without initiating classification, choosing a session pin or sending data.
  A profile that needs an external ranking at request time is inspected in
  declared order, under the feature's current key and project.
  """
  alias Ixway.Gateway.{Keys, ProfileAccess, Registry, Router, RoutingDecision}
  alias Ixway.Gateway.Routing.Declared

  @doc "Reports eligible destinations for a feature without dispatching an inference request."
  @spec preview(model :: String.t(), role :: String.t()) :: {:ok, RoutingDecision.t()} | :error
  def preview(model, role) when is_binary(model) do
    key = role_key(role)
    profile = profile(model, key)

    with :ok <- ProfileAccess.authorize(key, %{intent: profile}),
         {:ok, decision} <- preview(model, key_options(key, role), profile) do
      {:ok, decision}
    else
      _ -> :error
    end
  end

  def preview(_model, _role), do: :error

  # Even before the key is minted the setup page can show whether a model is
  # available. It still reports the missing key as a separate prerequisite.
  defp role_key(role) do
    case Keys.key_for_role(role) do
      {:ok, key} -> key
      _ -> %{}
    end
  end

  defp profile(model, key) do
    case {Registry.model_alias(model), Registry.intent_for(model, Map.get(key, :project_id))} do
      {:error, {:ok, profile}} -> profile
      _ -> nil
    end
  end

  defp key_options(key, role),
    do: [
      key_role: role,
      virtual_key_id: Map.get(key, :id),
      project_id: Map.get(key, :project_id),
      allowed_models: Map.get(key, :allowed_models)
    ]

  defp preview(model, options, profile) do
    case Router.preview(model, options) do
      {:error, :paid_preflight_not_supported} when not is_nil(profile) ->
        Router.preview(
          model,
          Keyword.put(options, :intent, %{profile | strategy: {Declared, []}})
        )

      result ->
        result
    end
  end
end
