defmodule Ixway.Observe.CaptureCodec do
  @moduledoc """
  Lossless capture compression using OTP's Zstandard implementation.

  Codec 0 is the original bytes, codec 1 a checksummed Zstandard frame.
  Compression defaults on through `observe.capture_compression`. During a
  rolling upgrade, set `IXWAY_CAPTURE_COMPRESSION=false` until every capture
  reader is upgraded. This does not enable body capture. Small or incompressible
  values retain codec 0. Hashes and lengths always describe decoded bytes.
  """

  require Logger
  alias Ixway.Operator.Settings

  @doc "Whether new captures use the compressed storage format."
  @spec enabled?() :: boolean()
  def enabled?, do: Settings.value!("observe.capture_compression")

  @doc "Encodes retained bytes; the codec travels beside the payload."
  @spec pack(binary() | nil, boolean()) :: {binary() | nil, 0 | 1}
  def pack(bytes, enabled?)
  def pack(nil, _enabled?), do: {nil, 0}

  def pack(bytes, true) when byte_size(bytes) >= 2048 do
    compressed =
      :zstd.compress(bytes, %{compressionLevel: 3, checksumFlag: true})
      |> IO.iodata_to_binary()

    if byte_size(compressed) * 10 < byte_size(bytes) * 9, do: {compressed, 1}, else: {bytes, 0}
  end

  def pack(bytes, _enabled?), do: {bytes, 0}

  @doc "Decodes a stored payload, refusing corrupt or unknown formats."
  @spec unpack(binary() | nil, integer()) :: binary() | nil
  def unpack(nil, _codec), do: nil
  def unpack(bytes, 0), do: bytes

  def unpack(bytes, 1) do
    bytes |> :zstd.decompress(%{windowLogMax: 27}) |> IO.iodata_to_binary()
  rescue
    _exception -> unavailable(:corrupt_frame)
  end

  def unpack(_bytes, _codec), do: unavailable(:unknown_codec)

  defp unavailable(reason) do
    Logger.error("capture payload unavailable (#{reason})")

    :telemetry.execute([:ixway, :observe, :capture_body_unavailable], %{count: 1}, %{
      reason: reason
    })

    nil
  end
end
