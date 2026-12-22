defmodule Ixway.Intel.Quantize do
  @moduledoc """
  Seeded random-hyperplane sign quantization: embedding f32 → packed bits.

  The BinaryShield step between embed and DP noise. Each of
  the `bits` output bits is the sign of the embedding's projection onto one
  random hyperplane; two embeddings' Hamming distance over those bits then
  approximates their angular distance, which is what makes the fingerprint a
  comparison artifact rather than a hash.

  The hyperplane matrix is drawn from `Nx.Random` under an explicit seed, so
  quantization is deterministic for a fixed seed — the property the golden
  fixtures pin — and the seed is therefore part of the pipeline version
  (`Ixway.Intel.Generation`): fingerprints quantized under different seeds
  live in different generations and are never compared.

  No package does this on Nx (surveyed 2026-08-20: `ex_lsh` and `simhash` are
  dormant text hashers, `spirit_fingers` is a Rust NIF for strings) — the
  ~30 lines below are the ecosystem answer.

  Runs on the globally configured backend, EXLA — the backend the golden
  fixtures pin (ADR-0023).
  """

  @doc """
  The `{dims, bits}` hyperplane matrix for a seed. Cached in
  `:persistent_term` — written once per `{seed, dims, bits}` for the life of
  the node, which is the access pattern `:persistent_term` is for (a
  per-request write would be the misuse).
  """
  @spec projection(seed :: integer(), dims :: pos_integer(), bits :: pos_integer()) ::
          Nx.Tensor.t()
  def projection(seed, dims, bits) do
    key = {__MODULE__, seed, dims, bits}

    case :persistent_term.get(key, nil) do
      nil ->
        {matrix, _key} = Nx.Random.normal(Nx.Random.key(seed), shape: {dims, bits})
        :persistent_term.put(key, matrix)
        matrix

      matrix ->
        matrix
    end
  end

  @doc """
  Sign-quantizes one embedding (`{dims}` f32) to a `{bits}` u8 tensor of 0/1.
  """
  @spec quantize(embedding :: Nx.Tensor.t(), projection :: Nx.Tensor.t()) :: Nx.Tensor.t()
  def quantize(embedding, projection) do
    embedding
    |> Nx.dot(projection)
    |> Nx.greater_equal(0.0)
    |> Nx.as_type(:u8)
  end

  @doc """
  Packs a `{bits}` 0/1 tensor into a big-endian bitstring binary, 8 bits per
  byte, first bit highest. `bits` must be a multiple of 8 — pipeline versions
  choose sizes accordingly, and anything else raises here rather than
  truncating silently.
  """
  @spec pack(bits_tensor :: Nx.Tensor.t()) :: binary()
  def pack(bits_tensor) do
    {bits} = Nx.shape(bits_tensor)

    if rem(bits, 8) != 0 do
      raise ArgumentError, "fingerprint width must be a multiple of 8, got: #{bits}"
    end

    weights = Nx.tensor([128, 64, 32, 16, 8, 4, 2, 1], type: :u8)

    bits_tensor
    |> Nx.reshape({div(bits, 8), 8})
    |> Nx.multiply(weights)
    |> Nx.sum(axes: [1])
    |> Nx.as_type(:u8)
    |> Nx.to_binary()
  end

  @doc "Unpacks `pack/1` output back to a `{bits}` 0/1 u8 tensor."
  @spec unpack(packed :: binary()) :: Nx.Tensor.t()
  def unpack(packed) when is_binary(packed) do
    bits = for <<bit::1 <- packed>>, do: bit
    Nx.tensor(bits, type: :u8)
  end
end
