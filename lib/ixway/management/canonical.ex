defmodule Ixway.Management.Canonical do
  @moduledoc "Deterministic JSON subset for management receipts: no floats, atom keys or duplicate fields."

  @doc "Encodes the supported management value types with deterministic object key ordering."
  @spec encode(value :: term()) :: binary()
  def encode(value), do: value |> encode_value() |> IO.iodata_to_binary()

  @doc "Hashes the canonical management encoding for receipt comparison."
  @spec digest(value :: term()) :: binary()
  def digest(value), do: :crypto.hash(:sha256, encode(value))

  defp encode_value(map) when is_map(map) and not is_struct(map) do
    pairs =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn
        {key, value} when is_binary(key) -> [Jason.encode!(key), ":", encode_value(value)]
        _ -> raise ArgumentError, "management JSON requires string keys"
      end)

    ["{", Enum.intersperse(pairs, ","), "}"]
  end

  defp encode_value(list) when is_list(list),
    do: ["[", Enum.intersperse(Enum.map(list, &encode_value/1), ","), "]"]

  defp encode_value(value)
       when is_binary(value) or is_integer(value) or is_boolean(value) or is_nil(value),
       do: Jason.encode!(value)

  defp encode_value(_), do: raise(ArgumentError, "unsupported management JSON value")
end
