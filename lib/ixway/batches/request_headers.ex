defmodule Ixway.Batches.RequestHeaders do
  @moduledoc "Bounded client constraints for gateway batches. Authentication and priority remain worker-owned."
  alias Ixway.Gateway.Intent

  @names ~w(x-ixway-capability x-ixway-residency x-ixway-latency-slo-ms x-ixway-max-cost-per-mtok x-ixway-required-capabilities)

  @doc "Lists the client constraints that may accompany a batch request."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "Checks header names and value bounds before constraints are retained."
  @spec valid?(term()) :: boolean()
  def valid?(headers) when is_map(headers) do
    Map.keys(headers) -- @names == [] and
      Enum.all?(headers, fn {_name, value} ->
        is_binary(value) and byte_size(value) in 1..1024 and
          not String.contains?(value, ["\r", "\n"])
      end) and match?({:ok, _}, Intent.parse_headers(headers))
  end

  def valid?(_headers), do: false
end
