defmodule Ixway.JSON.Object do
  @moduledoc """
  Decodes a complete JSON object with Ixway's Jason-compatible value contract.

  Keys remain binaries, null becomes `nil`, and duplicate members keep their
  first value. Integer tokens retain Jason's configured length bound. Arrays,
  scalars, malformed documents and trailing data return `{:error, :invalid_json}`.

  This is a pure decoder shared by ingress and asynchronous settlement. It
  neither rewrites bytes nor replaces ordered hash readers or any encoder.
  """

  @integer_digit_limit Application.compile_env(:jason, :decoding_integer_digit_limit, 1024)

  @doc "Decodes one complete JSON object, keeping the first value of each duplicate key."
  @spec decode(body :: binary()) :: {:ok, map()} | {:error, :invalid_json}
  def decode(body) when is_binary(body), do: decode(body, %{})

  @doc "Decode an object for byte-faithful forwarding where the authorized fields must be unambiguous."
  @spec decode_unique(binary()) :: {:ok, map()} | {:error, :invalid_json}
  def decode_unique(body) do
    decode(body, %{
      object_start: fn _ -> %{} end,
      object_push: &unique_member/3,
      object_finish: fn object, parent -> {object, parent} end
    })
  end

  @doc """
  Decodes one object and says whether readers could disagree about it.

  The third element is nil for a document without duplicate members, which
  costs a length check per object. Otherwise it is the document read again
  keeping the last value of each duplicate, as many providers do. A check on
  bytes that are forwarded as they are has to hold for both readings.
  """
  @spec decode_readings(body :: binary()) ::
          {:ok, first :: map(), last :: map() | nil} | {:error, :invalid_json}
  def decode_readings(body) when is_binary(body) do
    with {:ok, parsed} <- decode(body, %{object_finish: &finish_unique/2}),
         do: {:ok, parsed, nil}
  catch
    :throw, :duplicate_member ->
      with {:ok, first} <- decode(body),
           {:ok, last} <- decode(body, %{object_finish: &finish_last/2}),
           do: {:ok, first, last}
  end

  # The decoder collects members newest first.
  defp finish_unique(members, parent) do
    object = :maps.from_list(members)

    if map_size(object) == length(members),
      do: {object, parent},
      else: throw(:duplicate_member)
  end

  defp finish_last(members, parent), do: {members |> Enum.reverse() |> :maps.from_list(), parent}

  defp unique_member(key, _value, object) when is_map_key(object, key),
    do: :erlang.error(:invalid_json)

  defp unique_member(key, value, object), do: Map.put(object, key, value)

  defp decode(body, options) do
    case :json.decode(body, :ok, Map.merge(options, %{null: nil, integer: &integer/1})) do
      {%{} = parsed, :ok, <<>>} -> {:ok, parsed}
      _other -> {:error, :invalid_json}
    end
  catch
    :error, reason when reason in [:unexpected_end, :invalid_json] -> {:error, :invalid_json}
    :error, {:invalid_byte, _byte} -> {:error, :invalid_json}
    # OTP also reports an out-of-range float as an unexpected sequence.
    :error, {:unexpected_sequence, _bytes} -> {:error, :invalid_json}
  end

  # Both decoders normalize -0 to zero before invoking the integer decoder;
  # Jason's zero branch also bypasses the configurable token-length bound.
  defp integer("0"), do: 0

  defp integer(token) when byte_size(token) <= @integer_digit_limit,
    do: :erlang.binary_to_integer(token)

  defp integer(_token), do: :erlang.error(:invalid_json)
end
