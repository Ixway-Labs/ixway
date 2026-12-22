defmodule Ixway.Intel.FingerprintTest do
  @moduledoc """
  The pipeline end to end with no model in the loop: the stub embedder
  stands in for Bumblebee, and every other stage is the real one.
  """

  use ExUnit.Case, async: true

  alias Ixway.Intel.{Fingerprint, Generation}
  alias Ixway.IntelStubEmbedder
  alias Ixway.Security.Redact

  @params [bits: 64, epsilon: 2.0, seed: 42]

  setup do
    IntelStubEmbedder.reset()
    :ok
  end

  test "derives shape-pinned output" do
    {:ok, result} =
      Fingerprint.derive(
        "Summarize the deploy failure",
        IntelStubEmbedder,
        @params ++ [noise_key: Nx.Random.key(1)]
      )

    assert %{fingerprint: fingerprint, embedding: embedding} = result
    assert byte_size(fingerprint) == 8
    assert Nx.shape(embedding) == {IntelStubEmbedder.dims()}
    assert Nx.type(embedding) == {:f, 32}
    assert result.dims == IntelStubEmbedder.dims()
    assert result.bits == 64
    assert result.epsilon == 2.0
  end

  test "deterministic under an injected noise key, and only under one" do
    opts = @params ++ [noise_key: Nx.Random.key(9)]

    {:ok, a} = Fingerprint.derive("same text", IntelStubEmbedder, opts)
    {:ok, b} = Fingerprint.derive("same text", IntelStubEmbedder, opts)
    {:ok, c} = Fingerprint.derive("same text", IntelStubEmbedder, @params)
    {:ok, d} = Fingerprint.derive("same text", IntelStubEmbedder, @params)

    assert a.fingerprint == b.fingerprint
    # Production keys come from strong randomness — two underived draws
    # colliding on 64 bits would be the broken case.
    refute c.fingerprint == d.fingerprint
  end

  test "the embedder sees redacted text, never the PII" do
    text = "email sam@example.com about card 4111 1111 1111 1111"

    {:ok, result} = Fingerprint.derive(text, IntelStubEmbedder, @params)

    assert [seen] = IntelStubEmbedder.seen()
    refute seen =~ "sam@example.com"
    refute seen =~ "4111"
    assert seen =~ "[PII:email]"
    assert seen =~ "[PII:card]"
    assert result.redaction == %{email: 1, card: 1}
  end

  test "an embedder error propagates untouched for the worker to classify" do
    defmodule FailingEmbedder do
      @behaviour Ixway.Intel.Embedder
      def embed(_texts), do: {:error, :serving_unavailable}
      def model_id, do: "failing"
      def model_revision, do: "none"
    end

    assert Fingerprint.derive("text", FailingEmbedder, @params) ==
             {:error, :serving_unavailable}
  end

  test "generation identity covers every pipeline parameter" do
    params = %{bits: 64, epsilon: 2.0, seed: 42, sequence_length: 512}
    generation = Generation.new(IntelStubEmbedder, params)

    assert generation.model_id == "intel-stub"
    assert generation.model_revision == "stub-rev-1"

    assert generation.pipeline_version ==
             "ixway.fingerprint.v1(bits=64,eps=2.0,seed=42,seq=512," <>
               "redact=#{Redact.version()})"

    # Every parameter, not a hand-listed subset: a parameter added to the map
    # and forgotten in the version string fails here. `sequence_length` is in
    # the map because it is the tokenizer's truncation point — the same long
    # turn embeds differently under 256 and 512, so two nodes configured
    # differently would otherwise mint incomparable rows under one name.
    for key <- Map.keys(params) do
      changed = Map.update!(params, key, &bump/1)

      refute Generation.pipeline_version(changed) == generation.pipeline_version,
             "changing #{key} did not change the generation"
    end
  end

  defp bump(value) when is_float(value), do: value + 1.0
  defp bump(value) when is_integer(value), do: value + 1
end
