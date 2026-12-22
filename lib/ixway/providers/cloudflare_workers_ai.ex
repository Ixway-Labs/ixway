defmodule Ixway.Providers.CloudflareWorkersAI do
  @moduledoc """
  Workers AI chat generation through the account-scoped OpenAI-compatible API.

  The logical provider remains `cloudflare_workers_ai` for model metadata and
  accounting. The endpoint must be supplied explicitly; account IDs are not
  borrowed from the host environment. Tools, reasoning and streaming support
  remain model-specific claims, not capabilities conferred by registration.

  This adapter adds no retries, Worker deployment, AI Gateway, native Responses,
  embeddings or arbitrary `/run` operations. Matching Chat traffic still uses
  Ixway's byte-preserving passthrough, including provider-specific options.
  """

  use ReqLLM.Provider,
    id: :cloudflare_workers_ai,
    default_base_url: "",
    default_env_key: "CLOUDFLARE_API_TOKEN"

  alias ReqLLM.Error.API.Request, as: APIError
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  @provider_schema []

  @doc "Builds the account-scoped Chat API base from a Cloudflare Account ID."
  @spec endpoint(account_id :: String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def endpoint(account_id) do
    if Regex.match?(~r/\A[a-fA-F0-9]{32}\z/, account_id),
      do: {:ok, "https://api.cloudflare.com/client/v4/accounts/#{account_id}/ai/v1"},
      else: {:error, "Enter a Cloudflare Account ID of 32 hexadecimal characters."}
  end

  @impl ReqLLM.Provider
  def prepare_request(:chat, model, input, opts),
    do: Defaults.prepare_request(__MODULE__, :chat, model, input, opts)

  def prepare_request(operation, _model, _input, _opts),
    do: {:error, ArgumentError.exception("Workers AI adapter supports chat, not #{operation}")}

  @impl ReqLLM.Provider
  def build_body(request) do
    request
    |> Defaults.default_build_body()
    |> AdapterHelpers.translate_tool_choice_format()
  end

  # ReqLLM 1.29's buffered API.Response error loses headers. Retain the
  # provider's cooldown hint just as the streaming error path already does.
  @impl ReqLLM.Provider
  def decode_response({request, %Req.Response{status: status} = response}) when status != 200 do
    {request,
     APIError.exception(
       reason: "Workers AI API error",
       status: status,
       response_body: response.body,
       headers: %{"retry-after" => Req.Response.get_header(response, "retry-after")}
     )}
  end

  def decode_response(request_response),
    do: Defaults.default_decode_response(request_response)
end
