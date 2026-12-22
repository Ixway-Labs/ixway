defmodule Ixway.Intel.DP do
  @moduledoc """
  Differential-privacy noise for quantized fingerprints: bitwise randomized
  response.

  The pipeline order is redact → embed → quantize →
  **then** noise, so the mechanism operates on bits, not floats: each bit is
  flipped independently with probability `p = 1 / (1 + e^ε)`, the classic
  randomized-response mechanism, which is ε-differentially-private *per bit*
  with respect to that bit's value. Across a `k`-bit fingerprint the basic
  composition bound applies (`k·ε` in the worst case where one input bit
  could flip every output bit); the registry comparing fingerprints is built
  to tolerate exactly this noise floor, and the parameters travel with the
  fingerprint's generation so the tolerance is computable.

  Two seeding rules that must not be confused:

    * The *quantization* seed is fixed per generation — determinism there is
      what makes fingerprints comparable.
    * The *noise* key must be unpredictable in production (`random_key/0`,
      from `:crypto.strong_rand_bytes/1`) — noise derivable from the content
      would be removable, which is no privacy at all. Tests inject a fixed
      key to pin behaviour; production never does.

  No DP library exists for Elixir (surveyed 2026-08-20) — this module is the
  mechanism, hand-rolled on `Nx.Random`.
  """

  @doc """
  The per-bit flip probability for a given ε. Asserted directly by the
  property suite — the parameter *is* the privacy claim.
  """
  @spec flip_probability(epsilon :: float()) :: float()
  def flip_probability(epsilon) when is_float(epsilon) and epsilon > 0.0 do
    1.0 / (1.0 + :math.exp(epsilon))
  end

  @doc """
  Applies randomized response to a `{bits}` 0/1 u8 tensor. Returns the noised
  tensor and the advanced key, `Nx.Random`-style.
  """
  @spec apply(bits_tensor :: Nx.Tensor.t(), epsilon :: float(), key :: Nx.Tensor.t()) ::
          {Nx.Tensor.t(), Nx.Tensor.t()}
  def apply(bits_tensor, epsilon, key) do
    p = flip_probability(epsilon)
    {draws, next_key} = Nx.Random.uniform(key, shape: Nx.shape(bits_tensor))

    flip_mask = draws |> Nx.less(p) |> Nx.as_type(:u8)
    {Nx.bitwise_xor(bits_tensor, flip_mask), next_key}
  end

  @doc """
  A fresh, unpredictable noise key. Production path — never seeded from
  content or configuration.
  """
  @spec random_key() :: Nx.Tensor.t()
  def random_key do
    <<seed::unsigned-integer-63, _::1>> = :crypto.strong_rand_bytes(8)
    Nx.Random.key(seed)
  end
end
