defmodule Ixway.Dialect do
  @moduledoc """
  The pluggable ingress-dialect contract.

  A dialect owns: recognizing its wire endpoints, parsing a request body into
  the Anthropic-shaped normalized struct, shaping error envelopes, and
  extracting usage from a captured response — including the cached-input
  accounting discriminator.
  """

  alias Ixway.Chat

  @type usage :: Ixway.Pricing.usage()

  @doc "The upstream path requests of this dialect are forwarded to."
  @callback upstream_path(kind :: :chat | :count_tokens | :completions | :embeddings) ::
              String.t()

  @doc "Parses a decoded request body into the normalized struct."
  @callback parse_request(body :: map()) :: {:ok, Chat.Request.t()} | {:error, term()}

  @doc """
  Builds a dialect-shaped error response. Returns `{http_status, body_map}`.
  Kinds: `:authentication_error | :permission_error | :not_found_error |
  :invalid_request_error | :request_too_large | :overloaded_error | :api_error |
  :unknown_model`.
  """
  @callback error_body(kind :: atom(), message :: String.t(), request_id :: String.t() | nil) ::
              {pos_integer(), map()}

  @doc """
  Extracts `{normalized_usage, verbatim_usage_json}` from a captured response
  body. Both are nil when the response carries no usage (errors, interrupted
  streams with no `message_start`). NULL is preserved as NULL throughout —
  never coerced to 0.
  """
  @callback extract_usage(
              stream? :: boolean() | nil,
              http_status :: pos_integer() | nil,
              body :: binary() | nil
            ) :: {usage() | nil, map() | nil}

  @doc """
  The streamed half of `c:extract_usage/3` over an already-parsed SSE event
  list, for callers that hold the events. Settlement parses each captured
  body exactly once and shares the events between usage extraction and
  replay; `c:extract_usage/3` stays the byte-taking entry point
  and delegates its streamed clause through this.
  """
  @callback extract_usage_from_events(
              http_status :: pos_integer() | nil,
              events :: [Ixway.Dialect.SSE.json_event()]
            ) :: {usage() | nil, map() | nil}

  @doc "Resolves the ingress label to its wire implementation, including passthrough-only route kinds."
  @spec module!(atom()) :: module()
  def module!(:anthropic), do: Ixway.Dialect.Anthropic
  def module!(:openai_chat), do: Ixway.Dialect.OpenAIChat
  # Legacy `/v1/completions` is its own **ingress shape** and carries its own
  # label (ADR-0036): its body states `prompt`, a rendered conversation, where
  # the chat schema its family advertises states `messages`. Recording it as
  # `openai_chat` forced every reader downstream to re-derive the distinction
  # from a path string, which is the ADR-0025 lesson repeated.
  #
  # It resolves to the same module because the parts a dialect module owns —
  # the error envelope and the top-level `usage` object — genuinely are
  # OpenAI's. What differs is the request body, and nothing here reads it: the
  # gateway refuses to translate a completions request at all
  # (`egress_module/2`), so `parse_request/1` is never reached on this path.
  def module!(:openai_completions), do: Ixway.Dialect.OpenAIChat
  # `/v1/embeddings` (ADR-0293): passthrough-only like completions, but its
  # own module, because what it answers is not a chat response — the usage
  # object has no completion side and nothing in it is a turn.
  def module!(:openai_embeddings), do: Ixway.Dialect.OpenAIEmbeddings
  # The Gemini API (ADR-0294): its own wire, model and stream in the path.
  def module!(:gemini), do: Ixway.Dialect.Gemini
  def module!(:responses), do: Ixway.Dialect.Responses
  def module!(:system_one), do: Ixway.Dialect.SystemOne
end
