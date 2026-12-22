defmodule Ixway.Intel.QuantizeTest do
  @moduledoc """
  Quantization is deterministic for a fixed seed, and the golden fixture pins
  the quantized output to EXLA's arithmetic — the backend we ship is the
  backend we test (ADR-0023); a diverging backend or a changed projection
  turns this suite red instead of silently minting incomparable fingerprints.
  """

  use ExUnit.Case, async: true

  alias Ixway.Intel.Quantize

  @golden Path.join(__DIR__, "../../support/fixtures/intel/quantized_seed7.golden")

  test "golden: seed-7 embedding quantizes to the pinned bits on EXLA" do
    {embedding, _key} = Nx.Random.normal(Nx.Random.key(7), shape: {384})

    packed =
      embedding
      |> Quantize.quantize(Quantize.projection(84_202_608, 384, 256))
      |> Quantize.pack()

    assert Base.encode16(packed, case: :lower) == String.trim(File.read!(@golden))
  end

  test "deterministic for a fixed seed, distinct for a different one" do
    {embedding, _key} = Nx.Random.normal(Nx.Random.key(11), shape: {64})

    once = Quantize.quantize(embedding, Quantize.projection(1, 64, 128))
    again = Quantize.quantize(embedding, Quantize.projection(1, 64, 128))
    other_seed = Quantize.quantize(embedding, Quantize.projection(2, 64, 128))

    assert Nx.to_binary(once) == Nx.to_binary(again)
    refute Nx.to_binary(once) == Nx.to_binary(other_seed)
  end

  test "pack/unpack round-trips and packs eight bits per byte" do
    {embedding, _key} = Nx.Random.normal(Nx.Random.key(3), shape: {32})
    code = Quantize.quantize(embedding, Quantize.projection(5, 32, 64))

    packed = Quantize.pack(code)

    assert byte_size(packed) == 8
    assert Nx.to_binary(Quantize.unpack(packed)) == Nx.to_binary(code)
  end

  test "a non-byte-aligned width raises instead of truncating" do
    assert_raise ArgumentError, ~r/multiple of 8/, fn ->
      Quantize.pack(Nx.tensor([1, 0, 1], type: :u8))
    end
  end

  test "similar embeddings land nearer in Hamming distance than dissimilar ones" do
    # The property that makes a fingerprint a comparison artifact at all:
    # angular closeness survives quantization. A vector, a small perturbation
    # of it, and an independent vector — the perturbed pair must be closer.
    projection = Quantize.projection(7, 96, 256)
    {base, key} = Nx.Random.normal(Nx.Random.key(21), shape: {96})
    {nudge, key} = Nx.Random.normal(key, shape: {96})
    {far, _key} = Nx.Random.normal(key, shape: {96})

    near = Nx.add(base, Nx.multiply(nudge, 0.05))

    hamming = fn a, b ->
      Nx.to_number(
        Nx.sum(Nx.bitwise_xor(Quantize.quantize(a, projection), Quantize.quantize(b, projection)))
      )
    end

    assert hamming.(base, near) < hamming.(base, far)
  end
end
