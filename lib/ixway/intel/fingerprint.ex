defmodule Ixway.Intel.Fingerprint do
  @moduledoc """
  The BinaryShield-style pipeline: redact → embed →
  quantize → DP noise. The OSS core ships all of it, so anyone can check what
  a contribution carries: a quantized code of the redacted text with per-bit
  noise, never the text or the embedding. The noise bounds what each
  transmitted bit says about the code; it does not stop someone who already
  has a guess at the text from testing for it (see `Ixway.Intel.Sidecar`), and
  redaction is limited to what `Ixway.Security.Redact` recognizes. The
  proprietary part is only ever the trained model and the registry on the far
  side of the seam.

  Pure given an embedder: every other stage is deterministic under the
  parameter set (`Ixway.Intel.Generation.pipeline_version/1`) except the DP
  noise key, which must be unpredictable in production and is injectable in
  tests (`Ixway.Intel.DP`).
  """

  alias Ixway.Intel.{DP, Quantize}
  alias Ixway.Security.Redact

  @typedoc """
  One derived fingerprint. `embedding` stays inside the deployment (a
  distillation, ADR-0031); `fingerprint` — packed, noised — is the only
  artifact contribution ever ships.
  """
  @type result :: %{
          embedding: Nx.Tensor.t(),
          fingerprint: binary(),
          dims: pos_integer(),
          bits: pos_integer(),
          epsilon: float(),
          redaction: Ixway.Security.Redact.counts()
        }

  @doc """
  Runs the pipeline over one text.

  Options: `:bits` and `:epsilon` and `:seed` (the quantization projection
  seed) are required — callers pass `Ixway.Intel.params/0` so the values and
  the recorded pipeline version cannot drift apart. `:noise_key` injects the
  DP key in tests; production omits it and gets `DP.random_key/0`.
  """
  @spec derive(text :: String.t(), embedder :: module(), opts :: keyword()) ::
          {:ok, result()} | {:error, term()}
  def derive(text, embedder, opts) do
    bits = Keyword.fetch!(opts, :bits)
    epsilon = Keyword.fetch!(opts, :epsilon)
    seed = Keyword.fetch!(opts, :seed)

    {redacted, counts} = Redact.redact(text)

    with {:ok, [embedding]} <- embedder.embed([redacted]) do
      embedding = Nx.as_type(embedding, :f32)
      dims = Nx.size(embedding)

      code = Quantize.quantize(embedding, Quantize.projection(seed, dims, bits))
      noise_key = Keyword.get_lazy(opts, :noise_key, &DP.random_key/0)
      {noised, _key} = DP.apply(code, epsilon, noise_key)

      {:ok,
       %{
         embedding: embedding,
         fingerprint: Quantize.pack(noised),
         dims: dims,
         bits: bits,
         epsilon: epsilon,
         redaction: counts
       }}
    end
  end
end
