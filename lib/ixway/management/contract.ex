defmodule Ixway.Management.Contract do
  @moduledoc "Public, versioned management wire schema; no deployment configuration or secrets."
  @path Path.join([__DIR__, "../../../priv/contracts/management-v1.json"])
  @external_resource @path
  @json File.read!(@path)

  @doc "Returns the embedded wire schema for the management interface."
  @spec json() :: String.t()
  def json, do: @json

  @doc "Resolves a named schema while retaining the document’s shared definitions."
  @spec schema(name :: String.t()) :: map()
  def schema(name) do
    document = Jason.decode!(@json)
    Map.merge(document, Map.fetch!(document["$defs"], name))
  end
end
