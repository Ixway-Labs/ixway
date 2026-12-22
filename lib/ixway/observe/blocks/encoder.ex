defmodule Ixway.Observe.Blocks.Encoder do
  @moduledoc """
  Tagged, length-prefixed encoding of a decoded JSON value — the preimage a
  content-addressed block hash is taken over.

  Deliberately **not** `Jason.encode!`. `Ixway.Observe.Chain` already rejected
  delimiter-joined encoding in this codebase for the same reason: an encoding
  whose field boundaries are ambiguous lets two structurally different values
  hash identically. JSON adds a second hazard on top — its escaping behaviour
  is a configuration surface, and a content address must not be able to move
  because a library changed how it escapes a slash.

  So every value carries a type tag and every variable-length payload carries
  its byte length. `%{"a" => "bc"}` and `%{"ab" => "c"}` cannot collide, and a
  string that happens to contain the delimiter cannot forge structure.

  Map keys are sorted, so two maps with the same pairs encode identically
  regardless of the order the JSON parser produced.
  """

  @doc """
  Encodes a decoded JSON value as iodata.

  Floats are encoded via `:erlang.float_to_binary/2` in scientific notation so
  the same numeric value always produces the same bytes — `1.0` and `1.00`
  parse to the same float and must hash the same.
  """
  @spec encode(value :: term()) :: iodata()
  def encode(nil), do: "n"
  def encode(true), do: "b1"
  def encode(false), do: "b0"

  def encode(value) when is_binary(value) do
    ["s", Integer.to_string(byte_size(value)), ":", value]
  end

  def encode(value) when is_integer(value) do
    encoded = Integer.to_string(value)
    ["i", Integer.to_string(byte_size(encoded)), ":", encoded]
  end

  def encode(value) when is_float(value) do
    encoded = :erlang.float_to_binary(value, [:short])
    ["f", Integer.to_string(byte_size(encoded)), ":", encoded]
  end

  def encode(value) when is_list(value) do
    ["l", Integer.to_string(length(value)), ":", Enum.map(value, &encode/1)]
  end

  def encode(value) when is_map(value) do
    pairs =
      value
      |> Enum.sort_by(fn {key, _inner} -> to_string(key) end)
      |> Enum.map(fn {key, inner} -> [encode(to_string(key)), encode(inner)] end)

    ["m", Integer.to_string(map_size(value)), ":", pairs]
  end

  # Atoms only reach here from hand-built test data; the wire is all strings.
  def encode(value) when is_atom(value), do: encode(Atom.to_string(value))
end
