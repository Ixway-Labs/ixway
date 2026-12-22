defmodule Ixway.Intel.DPTest do
  @moduledoc """
  The DP parameters are asserted: the flip probability *is* the privacy
  claim, so the formula, its determinism under an injected key, and the
  empirical flip rate are all pinned. The golden fixes one draw's exact
  output on EXLA.
  """

  use ExUnit.Case, async: true

  alias Ixway.Intel.{DP, Quantize}

  @golden Path.join(__DIR__, "../../support/fixtures/intel/noised_seed7_key99.golden")

  test "flip probability is 1/(1+e^ε), the randomized-response mechanism" do
    assert_in_delta DP.flip_probability(2.0), 1.0 / (1.0 + :math.exp(2.0)), 1.0e-12
    assert_in_delta DP.flip_probability(0.5), 1.0 / (1.0 + :math.exp(0.5)), 1.0e-12

    # ε → stronger privacy budget means more noise, monotonically.
    assert DP.flip_probability(0.5) > DP.flip_probability(2.0)
    assert DP.flip_probability(2.0) > DP.flip_probability(8.0)
  end

  test "a non-positive ε is a contract violation, not a quiet no-op" do
    assert_raise FunctionClauseError, fn -> DP.flip_probability(0.0) end
    assert_raise FunctionClauseError, fn -> DP.flip_probability(-1.0) end
  end

  test "golden: seed-7 code noised under key 99 at ε=2.0 is pinned" do
    {embedding, _key} = Nx.Random.normal(Nx.Random.key(7), shape: {384})
    code = Quantize.quantize(embedding, Quantize.projection(84_202_608, 384, 256))

    {noised, _next} = DP.apply(code, 2.0, Nx.Random.key(99))

    assert noised |> Quantize.pack() |> Base.encode16(case: :lower) ==
             String.trim(File.read!(@golden))
  end

  test "deterministic under an injected key, different under another" do
    code = Nx.remainder(Nx.iota({128}), 2) |> Nx.as_type(:u8)

    {a, _} = DP.apply(code, 1.0, Nx.Random.key(5))
    {b, _} = DP.apply(code, 1.0, Nx.Random.key(5))
    {c, _} = DP.apply(code, 1.0, Nx.Random.key(6))

    assert Nx.to_binary(a) == Nx.to_binary(b)
    refute Nx.to_binary(a) == Nx.to_binary(c)
  end

  test "empirical flip rate tracks the stated probability" do
    bits = 20_000
    code = Nx.broadcast(Nx.tensor(0, type: :u8), {bits})
    epsilon = 2.0

    {noised, _} = DP.apply(code, epsilon, Nx.Random.key(1234))
    flips = Nx.to_number(Nx.sum(noised))

    expected = DP.flip_probability(epsilon) * bits
    # ±5 standard deviations of a Binomial(bits, p) — deterministic under the
    # fixed key, and wide enough that only a broken mechanism trips it.
    sigma = :math.sqrt(bits * DP.flip_probability(epsilon) * (1 - DP.flip_probability(epsilon)))

    assert abs(flips - expected) < 5 * sigma,
           "flips #{flips} vs expected #{expected} (σ=#{sigma})"
  end

  test "noise output stays a valid 0/1 code of the same shape" do
    code = Nx.remainder(Nx.iota({256}), 2) |> Nx.as_type(:u8)
    {noised, _} = DP.apply(code, 0.5, Nx.Random.key(9))

    assert Nx.shape(noised) == {256}
    assert Nx.to_number(Nx.all(Nx.less_equal(noised, 1))) == 1
  end

  test "random_key/0 draws are not reproducible from anything stored" do
    refute Nx.to_binary(DP.random_key()) == Nx.to_binary(DP.random_key())
  end
end
