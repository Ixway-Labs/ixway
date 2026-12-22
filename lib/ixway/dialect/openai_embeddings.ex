defmodule Ixway.Dialect.OpenAIEmbeddings do
  @moduledoc """
  OpenAI embeddings (`POST /v1/embeddings`), an ingress label of its own
  (ADR-0293), on the precedent of legacy completions (ADR-0036).

  Passthrough-only: the gateway relays the client's bytes to an
  `openai_chat`-dialect backend's `/v1/embeddings` and never translates, so
  `parse_request/1` refuses rather than build a chat request from an `input`
  that is not a conversation. Errors are OpenAI's envelope.

  Usage is the response's top-level `usage` object. `prompt_tokens` (or
  `total_tokens`, which some OpenAI-compatible servers report alone) is the
  input; an embedding generates no tokens, so output is `0` once the provider
  reported usage at all. A response without `usage` stays unknown, never zero.
  """

  @behaviour Ixway.Dialect

  alias Ixway.Dialect.OpenAIChat

  @impl true
  def upstream_path(_kind), do: "/v1/embeddings"

  @impl true
  def parse_request(_body), do: {:error, :passthrough_only}

  @impl true
  defdelegate error_body(kind, message, request_id), to: OpenAIChat

  @impl true
  def extract_usage(stream?, http_status, body)

  def extract_usage(_stream, status, _body) when is_integer(status) and status >= 400,
    do: {nil, nil}

  def extract_usage(_stream, _status, body) when body in [nil, ""], do: {nil, nil}

  def extract_usage(_stream, _status, body) do
    case Jason.decode(body) do
      {:ok, %{"usage" => usage}} when is_map(usage) -> {normalize_usage(usage), usage}
      _ -> {nil, nil}
    end
  end

  # Embeddings do not stream; a streamed capture carries no usage to read.
  @impl true
  def extract_usage_from_events(_http_status, _events), do: {nil, nil}

  @doc """
  Normalizes an embeddings `usage` object. Input absent means unknown, and
  then so is output: a zero is stated only beside a count the provider gave.
  """
  @spec normalize_usage(usage :: map()) :: Ixway.Pricing.usage()
  def normalize_usage(usage) do
    input =
      Enum.find_value(
        ~w(prompt_tokens input_tokens total_tokens),
        &non_negative_integer(usage[&1])
      )

    %{
      "input_tokens" => input,
      "output_tokens" => if(is_integer(input), do: 0),
      "cache_read_tokens" => nil,
      "cache_write_tokens" => nil,
      "cache_write_5m_tokens" => nil,
      "cache_write_1h_tokens" => nil,
      "reasoning_tokens" => nil,
      "input_includes_cached" => true
    }
  end

  defp non_negative_integer(value) when is_integer(value) and value >= 0, do: value
  defp non_negative_integer(_value), do: nil
end
