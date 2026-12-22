defmodule Ixway.PromptCache.WriteClassifier do
  @moduledoc """
  Cheap, versioned first-pass classification for an explicit provider write.

  Only an initial developer `input_text` prefix is treated as reusable. The
  byte floor avoids sending short, uncertain prefixes to an API whose actual
  minimum is measured in provider tokens. This is a decision heuristic, not
  a tokenizer or a savings estimate. Future deferred classifiers can produce
  evidence for this boundary; inference stays off the gateway path.
  """

  @min_prefix_bytes 4_096

  @doc "Identifies the prefix rule that produced a write decision."
  @spec revision() :: String.t()
  def revision, do: "stable-developer-prefix@1"

  @doc "Checks the initial developer prefix against the byte threshold for attempting a write."
  @spec classify(scan :: map()) :: {:write | :skip, atom()}
  def classify(%{openai_prefix: %{text_bytes: bytes}}) when bytes >= @min_prefix_bytes,
    do: {:write, :long_developer_prefix}

  def classify(%{openai_prefix: %{}}), do: {:skip, :short_developer_prefix}
  def classify(_scan), do: {:skip, :no_supported_prefix}
end
