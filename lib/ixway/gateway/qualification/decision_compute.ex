defmodule Ixway.Gateway.Qualification.DecisionCompute do
  @moduledoc "A native-Chat reservation cannot silently admit another inference protocol."
  alias Ixway.Gateway.Registry

  @doc "Refuses decision inference that would share a resource reserved for qualified native Chat."
  @spec check(map()) :: :ok | {:error, atom()}
  def check(profile) do
    shared =
      is_binary(profile["resource_key"]) or
        Enum.any?(Registry.backends(), fn backend ->
          backend.resource_authority == :qualified_v1 and
            endpoint(backend.base_url) == endpoint(profile["base_url"])
        end)

    if shared, do: {:error, :physical_decision_compute_unqualified}, else: :ok
  end

  defp endpoint(url) when is_binary(url) do
    uri = URI.parse(url)

    {uri.scheme, uri.host, uri.port,
     (uri.path || "") |> String.trim_trailing("/") |> String.trim_trailing("/v1")}
  end

  defp endpoint(_), do: nil
end
