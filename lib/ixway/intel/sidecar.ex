defmodule Ixway.Intel.Sidecar do
  @moduledoc """
  The contribution/consumption seam: what the OSS core is willing
  to say to a sidecar, and the whole of what it will accept back.

  **Nothing in this repository may assume the sidecar is present.** The seam
  is a behaviour resolved from configuration; unconfigured — the default —
  every caller gets `:unknown`/no-op and the suite passes end to end. The
  proprietary side implements this behaviour out of tree; the OSS core ships
  the entire pipeline that produces the payload, so what crosses the seam can
  be checked, which is the point.

  The payload is deliberately narrow: the packed, DP-noised fingerprint and
  its generation identity. No digest hash, no session, no key, no timestamps
  beyond what transport adds.

  ## What the noise buys, and what it does not

  Randomized response at ε bounds what each transmitted bit says about the
  matching bit of the quantized code: every bit may have been flipped, so no
  single bit of the code can be asserted from the transmitted one. The
  payload carries no text, embedding or digest hash, so the registry has no
  direct path from a fingerprint back to text. Beyond that per-bit bound, the
  pipeline does not measure or rule out what the code as a whole reveals
  about its input. The per-bit bound is the property the pipeline claims.

  It is **not** indistinguishability against an adversary who can *guess the
  plaintext*. Such an adversary can run the same public pipeline over their
  guess and compare Hamming distance — a match sits near `k·p` bits away
  while an unrelated prompt sits near `k/2` — so a contributed fingerprint
  remains a membership test for content someone already suspects. Leaving
  the digest hash out of the payload matters for the same reason it is not
  sufficient: a hash would make that test free and exact for *arbitrary*
  content, rather than requiring a specific guess.

  What actually protects the contents of a guessed prompt is the redaction
  step (`Ixway.Security.Redact`, which states its own limits), and the operator's
  consent to contribute at all. This module does not claim more than that,
  because a privacy posture that overstates itself is worse than one that is
  bounded and honest.
  """

  @typedoc "What crosses the seam, and nothing else."
  @type payload :: %{
          fingerprint: binary(),
          bits: pos_integer(),
          epsilon: float(),
          dims: pos_integer(),
          model_id: String.t(),
          model_revision: String.t(),
          pipeline_version: String.t()
        }

  @doc "Offers fingerprints to the registry. Best-effort; errors are counted, never retried here."
  @callback contribute(payloads :: [payload()]) :: :ok | {:error, term()}

  @doc "Asks for an efficacy score for one fingerprint."
  @callback efficacy(payload :: payload()) :: {:ok, float()} | :unknown
end
