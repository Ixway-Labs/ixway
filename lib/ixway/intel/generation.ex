defmodule Ixway.Intel.Generation do
  @moduledoc """
  The fingerprint's unit of measurement: which model, at which revision,
  through which pipeline (ADR-0023).

  A fingerprint is a comparison artifact — its whole value is that two
  fingerprints computed at different times can be compared — so the embedding
  model and every pipeline constant are units, exactly as a price row's
  effective window is (ADR-0005) and a label's taxonomy version is
  (ADR-0030). Rows from different generations are never compared; a model or
  parameter change appends a new generation beside the old (ADR-0017's
  shape), and every query in `Ixway.Intel` scopes to one triple.

  `pipeline_version/1` renders the constants *into* the version string
  rather than beside it, so there is no way to change a parameter without
  changing the identity.
  """

  alias Ixway.Security.Redact

  @enforce_keys [:model_id, :model_revision, :pipeline_version]
  defstruct [:model_id, :model_revision, :pipeline_version]

  @type t :: %__MODULE__{
          model_id: String.t(),
          model_revision: String.t(),
          pipeline_version: String.t()
        }

  @doc """
  The pipeline identity for a parameter set: fingerprint width, DP ε, the
  quantization projection seed, the tokenizer's truncation length, and the
  redaction detector-set version.

  Every parameter that can change the bytes out belongs in this string. The
  sequence length is the non-obvious one — it is the tokenizer's truncation
  point, so the same long turn embeds differently under 256 and 512, and
  comparing across the two would be comparing different measurements.
  """
  @spec pipeline_version(
          params :: %{
            bits: pos_integer(),
            epsilon: float(),
            seed: integer(),
            sequence_length: pos_integer()
          }
        ) :: String.t()
  def pipeline_version(%{bits: bits, epsilon: epsilon, seed: seed, sequence_length: sequence}) do
    "ixway.fingerprint.v1(bits=#{bits},eps=#{Float.to_string(epsilon)}," <>
      "seed=#{seed},seq=#{sequence},redact=#{Redact.version()})"
  end

  @doc "Builds the triple for an embedder module and parameter set."
  @spec new(embedder :: module(), params :: map()) :: t()
  def new(embedder, params) do
    %__MODULE__{
      model_id: embedder.model_id(),
      model_revision: embedder.model_revision(),
      pipeline_version: pipeline_version(params)
    }
  end
end
