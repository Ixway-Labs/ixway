defmodule Ixway.Operator.ProviderAuth do
  @moduledoc """
  Reviewed credential defaults for the backend editor.

  Credential storage and wire authentication are independent choices. These
  defaults apply only to new or explicitly changed credentials; existing
  configurations are never silently rewritten. Native providers still own
  their final authentication (including signing and token refresh).

  Unknown/custom providers require an explicit scheme rather than inheriting
  an assumed header. The provider inventory test forces a review on upgrades.
  """

  @bearer ~w(alibaba alibaba_cn atlascloud cerebras cheaperinference cloudflare_workers_ai cohere deepseek fireworks_ai
             github_copilot groq inference lmstudio meta minimax mistral moonshotai nearai nvidia
             ollama openai openai_codex openrouter reflection stepfun stepfun_ai superlinked typesafe uberllm venice vllm xai
             zai zai_coder zai_coding_plan zenmux amazon_bedrock google_vertex)
  @schemes [
    {"Bearer token · Authorization: Bearer", "bearer"},
    {"Anthropic API key · x-api-key", "api_key"},
    {"Google API key · x-goog-api-key", "google_api_key"},
    {"Azure API key · api-key", "azure_api_key"},
    {"ElevenLabs API key · xi-api-key", "elevenlabs_api_key"}
  ]

  @doc "Lists the supported authentication schemes and their editor labels."
  @spec schemes() :: [{String.t(), String.t()}]
  def schemes, do: @schemes

  @doc "Lists providers with reviewed credential defaults."
  @spec reviewed_providers() :: [String.t()]
  def reviewed_providers, do: @bearer ++ ~w(anthropic google azure elevenlabs)

  @doc "Chooses the suggested authentication scheme for the connection’s provider and origin."
  @spec recommended(map()) :: String.t() | nil
  def recommended(params) do
    if URI.parse(params["base_url"] || "").host == "ollama.com",
      do: "bearer",
      else: provider_scheme(params)
  end

  defp provider_scheme(%{"provider" => "anthropic"}), do: "api_key"
  defp provider_scheme(%{"provider" => "google", "dialect" => "openai_chat"}), do: "bearer"
  defp provider_scheme(%{"provider" => "google"}), do: "google_api_key"
  defp provider_scheme(%{"provider" => "elevenlabs"}), do: "elevenlabs_api_key"
  defp provider_scheme(%{"provider" => "azure", "dialect" => "anthropic"}), do: "api_key"
  # Bedrock's Anthropic Messages route takes its API key as `x-api-key`; the
  # OpenAI routes take the same key as Bearer.
  defp provider_scheme(%{"provider" => "amazon_bedrock", "dialect" => "anthropic"}),
    do: "api_key"

  defp provider_scheme(%{"provider" => "azure"} = params) do
    if URI.parse(params["base_url"] || "").host |> foundry_host?(),
      do: "bearer",
      else: "azure_api_key"
  end

  defp provider_scheme(%{"provider" => provider}) when provider in @bearer, do: "bearer"

  defp provider_scheme(%{"provider" => provider, "dialect" => "anthropic"})
       when provider in ~w(togetherai deepinfra huggingface baseten sambanova novita_ai ollama_cloud),
       do: "bearer"

  defp provider_scheme(params), do: dialect_scheme(params)
  defp dialect_scheme(%{"dialect" => "anthropic"}), do: "api_key"

  defp dialect_scheme(%{"dialect" => dialect}) when dialect in ~w(openai_chat responses),
    do: "bearer"

  defp dialect_scheme(_params), do: nil

  @doc "Resolves an explicit or recommended scheme against the allowed choices."
  @spec scheme(map()) :: {:ok, String.t()} | {:error, String.t()}
  def scheme(params) do
    selected = params["auth_scheme"]
    value = if selected in [nil, "", "recommended"], do: recommended(params), else: selected

    if Enum.any?(@schemes, fn {_label, scheme} -> scheme == value end),
      do: {:ok, value},
      else: {:error, "Choose an authentication scheme for this endpoint."}
  end

  @doc "Returns the editor label for an authentication scheme."
  @spec label(String.t() | nil) :: String.t()
  def label(scheme),
    do:
      Enum.find_value(@schemes, scheme || "Choose a scheme", fn
        {label, ^scheme} -> label
        _ -> nil
      end)

  @doc "Suggests a credential source for a new connection."
  @spec default_source(map()) :: String.t()
  def default_source(params) do
    if URI.parse(params["base_url"] || "").host == "ollama.com",
      do: "new_secret",
      else: provider_source(params)
  end

  defp provider_source(%{"provider" => provider})
       when provider in ~w(amazon_bedrock google_vertex github_copilot openai_codex),
       do: "provider"

  defp provider_source(%{"provider" => provider, "engine" => engine})
       when provider in ~w(ollama lmstudio vllm) and engine != "cloud",
       do: "none"

  defp provider_source(_params), do: "new_secret"

  defp foundry_host?(host) when is_binary(host),
    do: String.ends_with?(host, ".services.ai.azure.com")

  defp foundry_host?(_host), do: false
end
