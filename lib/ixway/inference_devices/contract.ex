defmodule Ixway.InferenceDevices.Contract do
  @moduledoc """
  Version 1 of the inert HTTPS/JSON inference-device control contract.

  The portable schema owns structural bounds; `Validation` owns cross-field
  invariants. Neither validation nor a supplied approval identity establishes
  authority, freshness, hardware attestation, custody or route eligibility.
  Callers must authenticate first and enforce current approval and durable
  fences off the request path. No endpoint or background process is installed.

  Wire input must use `decode/2`: decoding directly to maps loses duplicate-key
  evidence. Both entry points reject coercions, unsafe integers, floats, structs,
  unknown fields and excessive bytes/depth/nodes. Errors never include input.
  Documents are limited to 65,536 bytes, depth 12, 4,096 value nodes, and 512
  UTF-8 bytes per string. The schema further bounds each collection and field.

  `digest/2` hashes UTF-8 compact JSON with sorted string keys, integer decimal
  numbers, JSON string escapes, unchanged Unicode and unchanged array order.
  The hashed envelope includes the contract name and document kind. This is
  the restricted `Ixway.Management.Canonical` encoding, not an RFC 8785 claim.
  Golden bytes and a SHA-256 are published beside the schema for other clients.
  """

  alias Ixway.InferenceDevices.Validation
  alias Ixway.Management.Canonical
  alias Jason.OrderedObject

  @path Path.join([__DIR__, "../../../priv/contracts/inference-device-v1.json"])
  @external_resource @path
  @json File.read!(@path)
  @kinds ~w(topology inventory resource_policy desired_state observed_state command_result state fence)a
  @max_integer 9_007_199_254_740_991

  @type kind ::
          :topology
          | :inventory
          | :resource_policy
          | :desired_state
          | :observed_state
          | :command_result
          | :state
          | :fence

  @doc "Portable draft 2020-12 schema, including all document definitions."
  @spec json() :: String.t()
  def json, do: @json

  @doc "One definition with its local references; unknown kinds are programmer errors."
  @spec schema(kind :: kind()) :: map()
  def schema(kind) when kind in @kinds do
    document = Jason.decode!(@json)
    Map.put(document, "$ref", "#/$defs/" <> Atom.to_string(kind))
  end

  @doc "Select the highest mutually supported version; v1 currently supports only 1."
  @spec negotiate(offered :: term()) :: {:ok, pos_integer()} | {:error, atom()}
  def negotiate(offered) when is_list(offered) and length(offered) in 1..8 do
    cond do
      not Enum.all?(offered, &(is_integer(&1) and &1 in 1..65_535)) or
          Enum.uniq(offered) != offered ->
        {:error, :invalid_versions}

      1 in offered ->
        {:ok, 1}

      true ->
        {:error, :incompatible_version}
    end
  end

  def negotiate(_offered), do: {:error, :invalid_versions}

  @doc "Decode bounded raw JSON, rejecting repeated (including escaped) object keys."
  @spec decode(kind :: kind(), json :: binary()) :: {:ok, map()} | {:error, atom()}
  def decode(kind, json) when is_binary(json) and byte_size(json) <= 65_536 do
    with {:ok, ordered} <- parse(json),
         {:ok, value, _remaining} <- walk(ordered, 4096, 0),
         :ok <- validate(kind, value) do
      {:ok, value}
    end
  end

  def decode(_kind, json) when is_binary(json), do: {:error, :payload_too_large}
  def decode(_kind, _json), do: {:error, :invalid_json}

  @doc "Validate decoded JSON without dropping fields, filling defaults or casting values."
  @spec validate(kind :: kind(), document :: term()) :: :ok | {:error, atom()}
  def validate(kind, document) when kind in @kinds do
    with {:ok, value, _remaining} <- walk(document, 4096, 0),
         :ok <- byte_bound(value),
         :ok <- structure(kind, value) do
      Validation.check(kind, value)
    end
  end

  def validate(_kind, _document), do: {:error, :unknown_document}

  @doc "Domain-separated lowercase SHA-256 of a validated, complete document."
  @spec digest(kind :: kind(), document :: map()) :: {:ok, String.t()} | {:error, atom()}
  def digest(kind, document) do
    with :ok <- validate(kind, document) do
      hash =
        Canonical.digest(%{
          "contract" => "ixway.inference-device",
          "kind" => Atom.to_string(kind),
          "document" => document
        })

      {:ok, Base.encode16(hash, case: :lower)}
    end
  end

  defp parse(json) do
    case Jason.decode(json, objects: :ordered_objects) do
      {:ok, value} -> {:ok, value}
      {:error, _error} -> {:error, :invalid_json}
    end
  end

  defp byte_bound(value) do
    if byte_size(Canonical.encode(value)) <= 65_536,
      do: :ok,
      else: {:error, :payload_too_large}
  end

  defp structure(kind, value) do
    case JSV.validate(value, JSV.build!(schema(kind)), cast: false) do
      {:ok, _value} -> :ok
      {:error, _error} -> {:error, :invalid_schema}
    end
  end

  defp walk(_value, remaining, _depth) when remaining <= 0, do: {:error, :too_many_nodes}
  defp walk(_value, _remaining, depth) when depth > 12, do: {:error, :too_deep}

  defp walk(%OrderedObject{values: pairs}, remaining, depth),
    do: walk_object(pairs, remaining - 1, depth)

  defp walk(value, remaining, depth) when is_map(value) and not is_struct(value),
    do: walk_object(Map.to_list(value), remaining - 1, depth)

  defp walk(values, remaining, depth) when is_list(values) do
    Enum.reduce_while(values, {:ok, [], remaining - 1}, fn value, {:ok, acc, left} ->
      case walk(value, left, depth + 1) do
        {:ok, normalized, rest} -> {:cont, {:ok, [normalized | acc], rest}}
        error -> {:halt, error}
      end
    end)
    |> reverse_values()
  end

  defp walk(value, remaining, _depth) when is_binary(value) do
    cond do
      not String.valid?(value) -> {:error, :invalid_json_value}
      byte_size(value) > 512 -> {:error, :string_too_large}
      true -> {:ok, value, remaining - 1}
    end
  end

  defp walk(value, remaining, _depth)
       when is_integer(value) and value >= -@max_integer and value <= @max_integer,
       do: {:ok, value, remaining - 1}

  defp walk(value, remaining, _depth) when is_boolean(value) or is_nil(value),
    do: {:ok, value, remaining - 1}

  defp walk(_value, _remaining, _depth), do: {:error, :invalid_json_value}

  defp walk_object(pairs, remaining, depth) do
    Enum.reduce_while(pairs, {:ok, %{}, remaining}, fn {key, value}, {:ok, acc, left} ->
      with true <- is_binary(key) and String.valid?(key) and byte_size(key) <= 512,
           false <- Map.has_key?(acc, key),
           {:ok, normalized, rest} <- walk(value, left, depth + 1) do
        {:cont, {:ok, Map.put(acc, key, normalized), rest}}
      else
        true -> {:halt, {:error, :duplicate_field}}
        false -> {:halt, {:error, :invalid_json_value}}
        error -> {:halt, error}
      end
    end)
  end

  defp reverse_values({:ok, values, remaining}), do: {:ok, Enum.reverse(values), remaining}
  defp reverse_values(error), do: error
end
