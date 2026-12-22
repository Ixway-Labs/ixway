defmodule Ixway.Providers.Nvidia do
  @moduledoc """
  NVIDIA-hosted NIM chat generation through ReqLLM's OpenAI Chat defaults.

  Registered before Ixway's topology is loaded. NVIDIA remains the logical
  provider for routing, discovery and accounting; neither LLMDB's catalog-only
  flag nor a zero catalog tariff establishes account access. This adapter adds
  no HTTP stack, retries, quota estimates or fallback provider.

  Model-specific tools and reasoning support still come from declarations or
  catalog evidence. The shared codec preserves `reasoning_content`; it does not
  interpret model-specific prose tags as reasoning. Non-chat NIM operations
  (embeddings, reranking, images and GPU hosting) are outside this adapter.
  """

  use ReqLLM.Provider,
    id: :nvidia,
    default_base_url: "https://integrate.api.nvidia.com/v1",
    default_env_key: "NVIDIA_API_KEY"

  alias ReqLLM.Error.API.Request, as: APIError
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  @provider_schema []

  @impl ReqLLM.Provider
  def prepare_request(:chat, model, input, opts),
    do: Defaults.prepare_request(__MODULE__, :chat, model, input, opts)

  def prepare_request(operation, _model, _input, _opts),
    do: {:error, ArgumentError.exception("NVIDIA hosted adapter supports chat, not #{operation}")}

  @impl ReqLLM.Provider
  def build_body(request) do
    request
    |> Defaults.default_build_body()
    |> AdapterHelpers.translate_tool_choice_format()
  end

  # The default buffered decoder in ReqLLM 1.29 builds API.Response, which
  # loses headers before Step.Error converts it to API.Request. Streaming
  # already carries them. Keep the cooldown hint through the supported
  # provider response callback, without changing successful decoding.
  @impl ReqLLM.Provider
  def decode_response({request, %Req.Response{status: status} = response}) when status != 200 do
    {request,
     APIError.exception(
       reason: "NVIDIA API error",
       status: status,
       response_body: response.body,
       headers: %{"retry-after" => Req.Response.get_header(response, "retry-after")}
     )}
  end

  def decode_response(request_response),
    do: Defaults.default_decode_response(request_response)
end
