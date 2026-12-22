defmodule Ixway.Observe.Extract.Backend.Anthropic do
  @moduledoc """
  The Anthropic-dialect labeling client: `/v1/messages` against
  any engine speaking the dialect — a local engine's Anthropic surface, or
  the real API, which is a data-egress decision the operator makes
  explicitly (`config/runtime.exs`; digests contain real prompt text).
  """

  @behaviour Ixway.Observe.Extract.Backend

  alias Ixway.Agents.Inference
  alias Ixway.Intelligence.Connections
  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Observe.Extract.Prompt

  @max_tokens 1_024

  @impl true
  def id, do: "anthropic:#{HTTP.config(:base_url)}"

  @impl true
  def label_turn(digest, authorize \\ fn -> :ok end),
    do: direct(Prompt.instructions(), digest, authorize)

  @impl true
  def label_call(digest, authorize \\ fn -> :ok end),
    do: direct(Prompt.call_instructions(), digest, authorize)

  @impl true
  def label_session(digest, authorize \\ fn -> :ok end),
    do: direct(Prompt.session_instructions(), digest, authorize)

  defp direct(instructions, digest, authorize) do
    config = HTTP.config()

    if Connections.private?(config[:model]) do
      {:error, :authority_revoked}
    else
      label(
        config[:base_url],
        auth(config[:api_key]),
        config[:model],
        instructions,
        digest,
        authorize
      )
    end
  end

  @doc false
  # The dialect shared with the `self` loopback, which differs only in where
  # it points and what credential it presents.
  @spec label(
          base_url :: String.t(),
          headers :: [{String.t(), String.t()}],
          model :: String.t(),
          instructions :: String.t(),
          digest :: String.t()
        ) :: {:ok, %{label: map(), model_id: String.t()}} | {:error, term()}
  def label(base_url, headers, model, instructions, digest, authorize \\ fn -> :ok end) do
    opts =
      [
        authorize: authorize,
        model: model,
        base_url: base_url,
        headers: headers,
        api_key:
          Enum.find_value(headers, fn {key, value} -> if key == "x-api-key", do: value end),
        params: params()
      ]
      |> Keyword.merge(Keyword.take(HTTP.config(), [:provider]))

    with {:ok, result} <- Inference.run(instructions, digest, opts),
         {:ok, label} <- Prompt.parse(result.text) do
      {:ok, %{label: label, model_id: result.model_id, request_id: result.request_id}}
    else
      {:error, %{reason: :authority_revoked}} -> {:error, :authority_revoked}
      {:error, reason} -> HTTP.inference_error(reason)
    end
  end

  defp params do
    params = [max_tokens: @max_tokens, temperature: 0.0]

    case HTTP.config(:thinking) do
      false -> Keyword.put(params, :provider_options, thinking: %{type: "disabled"})
      true -> Keyword.put(params, :provider_options, thinking: %{type: "enabled"})
      nil -> params
    end
  end

  defp auth(nil), do: []
  defp auth(key), do: [{"x-api-key", key}]
end
