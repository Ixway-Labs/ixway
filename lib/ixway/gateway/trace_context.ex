defmodule Ixway.Gateway.TraceContext do
  @moduledoc """
  Bounded W3C Trace Context parsing for the gateway hot path.

  Only version `00` is accepted. Invalid input is data, never an exception:
  callers record the provenance and continue without a correlation identity.
  """

  @type t :: %{
          trace_id: binary(),
          parent_span_id: binary(),
          flags: 0..255,
          sampled: boolean()
        }

  @doc "Distinguishes an absent traceparent from an invalid version, ID or flags field."
  @spec parse(value :: String.t() | nil) :: {:ok, t()} | {:error, atom()} | :absent
  def parse(nil), do: :absent

  def parse(
        <<"00-", trace_hex::binary-size(32), "-", parent_hex::binary-size(16), "-",
          flags_hex::binary-size(2)>>
      ) do
    with {:ok, trace_id} <- decode_id(trace_hex, 16),
         {:ok, parent_span_id} <- decode_id(parent_hex, 8),
         {:ok, <<flags>>} <- decode_hex(flags_hex) do
      {:ok,
       %{
         trace_id: trace_id,
         parent_span_id: parent_span_id,
         flags: flags,
         sampled: Bitwise.band(flags, 1) == 1
       }}
    else
      _invalid -> {:error, :invalid_traceparent}
    end
  end

  def parse(value) when is_binary(value), do: {:error, :invalid_traceparent}

  @doc "Hashes at most 512 bytes of trace state and drops missing or oversized values."
  @spec tracestate_hash(value :: String.t() | nil) :: binary() | nil
  def tracestate_hash(nil), do: nil

  def tracestate_hash(value) when is_binary(value) and byte_size(value) <= 512,
    do: :crypto.hash(:sha256, value)

  def tracestate_hash(_oversized), do: nil

  defp decode_id(hex, size) do
    with {:ok, value} when byte_size(value) == size <- decode_hex(hex),
         false <- all_zero?(value) do
      {:ok, value}
    else
      _invalid -> :error
    end
  end

  defp decode_hex(hex) do
    if Enum.all?(:binary.bin_to_list(hex), &(&1 in ?0..?9 or &1 in ?a..?f)) do
      case Base.decode16(hex, case: :lower) do
        {:ok, value} -> {:ok, value}
        :error -> :error
      end
    else
      :error
    end
  end

  defp all_zero?(value), do: value == :binary.copy(<<0>>, byte_size(value))
end
