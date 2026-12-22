defmodule Ixway.Observe.Extract.Backend.OpenAI do
  @moduledoc """
  The OpenAI-compatible labeling client: chat completions against
  any engine speaking the dialect — Ollama's `/v1`, llama.cpp, vLLM, or the
  real thing. The local-first default configuration points here.

  Native since ADR-0119. It kept its own HTTP client until Lemieux could be
  told which wire protocol an endpoint speaks: without that, the model
  catalogue decides, and a catalogue entry preferring the Responses API sends
  a Responses request to a gateway that only accepts Chat Completions
  (ADR-0108's feedback). `wire_protocol: "openai_chat"` pins it, so no
  catalogue change can move the endpoint or the encoding.

  `response_format: json_object` asks for constrained decoding where the
  server honors it; the tolerant parse still guards the ones that don't.
  `api_key` is optional because the common case is a local engine that wants
  no credential at all — and one that is handed a credential it never asked
  for may refuse the request, which is why the native provider's outgoing
  authorization is stripped rather than merely left unset.

  One thing the HTTP client had that this does not: the served model from the
  response body. A resolved model is now the gateway's own disclosure through
  `x-ixway-resolved-model`, never inferred, so an endpoint that does not send
  it is recorded under the model that was asked for — as the Anthropic
  backend already was.
  """

  @behaviour Ixway.Observe.Extract.Backend

  alias Ixway.Agents.Inference
  alias Ixway.Intelligence.Connections
  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Observe.Extract.Prompt

  @max_tokens 1_024

  @impl true
  def id, do: "openai:#{HTTP.config(:base_url)}"

  @impl true
  def label_turn(digest, authorize \\ fn -> :ok end),
    do: label(Prompt.instructions(), digest, authorize)

  @impl true
  def label_call(digest, authorize \\ fn -> :ok end),
    do: label(Prompt.call_instructions(), digest, authorize)

  @impl true
  def label_session(digest, authorize \\ fn -> :ok end),
    do: label(Prompt.session_instructions(), digest, authorize)

  defp label(instructions, digest, authorize) do
    config = HTTP.config()

    if Connections.private?(config[:model]),
      do: {:error, :authority_revoked},
      else: direct(config, instructions, digest, authorize)
  end

  defp direct(config, instructions, digest, authorize) do
    opts =
      [
        authorize: authorize,
        dialect: :openai,
        wire_protocol: "openai_chat",
        model: config[:model],
        base_url: config[:base_url],
        api_key: config[:api_key],
        params: params()
      ]
      |> Keyword.merge(Keyword.take(config, [:provider]))

    with {:ok, result} <- Inference.run(instructions, digest, opts),
         {:ok, label} <- Prompt.parse(result.text) do
      {:ok, %{label: label, model_id: result.model_id, request_id: result.request_id}}
    else
      {:error, %{reason: :authority_revoked}} -> {:error, :authority_revoked}
      {:error, reason} -> HTTP.inference_error(reason)
    end
  end

  # This dialect's vocabulary for `IXWAY_EXTRACT_THINKING`. Ollama, vLLM and
  # OpenAI itself all read `reasoning_effort`; `"none"` is the off switch and
  # is what a thinking Ollama model needs to stop reasoning at all. Unset
  # sends nothing, leaving the model's default alone.
  defp params do
    params = [
      max_tokens: @max_tokens,
      temperature: 0.0,
      response_format: %{type: "json_object"}
    ]

    case HTTP.config(:thinking) do
      false -> Keyword.put(params, :reasoning_effort, "none")
      _unset_or_enabled -> params
    end
  end
end
