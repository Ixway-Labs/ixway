defmodule Ixway.Egress.ErrorMap do
  @moduledoc """
  The dialect error-mapping table (docs/architecture.md): pure translation
  of OpenAI-shaped upstream errors into the Anthropic error envelope.

  Status mapping: 400 → `invalid_request_error`, 401 → `authentication_error`,
  402 → `billing_error`, 403 → `permission_error`, 404 → `not_found_error`,
  429 → `rate_limit_error`, 503 → `overloaded_error` re-statused to
  Anthropic's 529, 504 → `timeout_error`, any other 5xx → `api_error` (500).
  Unmapped 4xx degrade to `invalid_request_error` (400) — "absent beats wrong"
  over inventing envelope members Anthropic clients don't know.

  `billing_error` and `timeout_error` are real members of Anthropic's error
  union but not of the 7-kind table `error_body/3` in `Ixway.Dialect.Anthropic`
  knows, so their envelopes are constructed here (same shape) rather than
  routed through the dialect, which would raise.

  Upstream message text is preserved verbatim, with one deliberate synthesis
  (docs/architecture.md#transport-and-dialects): context-window overflows must reach an
  Anthropic-dialect client as an `invalid_request_error` whose message
  contains the literal `prompt is too long` — Claude Code's auto-compact
  matches that exact wording. The original upstream message rides behind it
  for humans.

  These functions never touch a conn: the caller decides between pre-stream
  status delivery and the in-band `event: error` frame (both paths are
  required).
  """

  # Substrings (matched case-insensitively) that mark a context-window
  # overflow across OpenAI-compatible servers: OpenAI's prose, its error
  # code, and the vLLM/Ollama "please reduce the length" phrasing.
  @context_overflow_markers [
    "maximum context length",
    "context_length_exceeded",
    "reduce the length"
  ]

  @typedoc ~S(An Anthropic error envelope: `{"type": "error", "error": {...}}`.)
  @type envelope :: %{required(String.t()) => term()}

  @doc """
  Maps an upstream OpenAI-dialect error onto `{anthropic_status, envelope}`.

  `body` may be the decoded JSON envelope (`%{"error" => %{...}}`), the bare
  inner error object (ReqLLM's streaming failure path pre-extracts it), a
  `%{"error" => "string"}` variant (Ollama), a raw non-JSON binary (kept as
  the message text), or nil.
  """
  @spec map_openai_error(status :: pos_integer(), body :: map() | binary() | nil) ::
          {anthropic_status :: pos_integer(), envelope()}
  def map_openai_error(status, body) when is_integer(status) do
    message = extract_message(body) || "upstream error (HTTP #{status})"

    if context_overflow?(message) do
      {400, envelope(:invalid_request_error, "prompt is too long: " <> message)}
    else
      {kind, anthropic_status} = classify(status)
      {anthropic_status, envelope(kind, message)}
    end
  end

  @doc """
  The mirror: maps an upstream **Anthropic**-dialect error onto
  `{status, openai_envelope}`, for an OpenAI-dialect client served by an
  Anthropic backend.

  Simpler than the forward direction, because OpenAI's envelope is flatter:
  the status passes through unchanged except Anthropic's non-standard 529,
  which becomes 503 — no OpenAI SDK knows 529, and several treat an unknown
  5xx as non-retryable. `type` maps onto OpenAI's small vocabulary and the
  upstream message is preserved verbatim.

  There is no counterpart to the `prompt is too long` synthesis here. That
  exists because Claude Code matches those exact words; OpenAI clients key off
  `code: "context_length_exceeded"`, which is set when the upstream said the
  context was exceeded.
  """
  @spec map_anthropic_error(status :: pos_integer(), body :: map() | binary() | nil) ::
          {pos_integer(), envelope()}
  def map_anthropic_error(status, body) when is_integer(status) do
    message = extract_message(body) || "upstream error (HTTP #{status})"
    overflow? = context_overflow?(message) or String.contains?(message, "prompt is too long")

    error =
      %{
        "message" => message,
        "type" => openai_type(status),
        "param" => nil,
        "code" => if(overflow?, do: "context_length_exceeded")
      }

    {openai_status(status), %{"error" => error}}
  end

  # Anthropic's 529 has no OpenAI counterpart; 503 is the overloaded status
  # every OpenAI client already retries.
  defp openai_status(529), do: 503
  defp openai_status(status), do: status

  defp openai_type(400), do: "invalid_request_error"
  defp openai_type(401), do: "authentication_error"
  defp openai_type(403), do: "permission_error"
  defp openai_type(404), do: "not_found_error"
  defp openai_type(429), do: "rate_limit_error"
  defp openai_type(status) when status in 400..499, do: "invalid_request_error"
  defp openai_type(_status), do: "api_error"

  defp classify(400), do: {:invalid_request_error, 400}
  defp classify(401), do: {:authentication_error, 401}
  defp classify(402), do: {:billing_error, 402}
  defp classify(403), do: {:permission_error, 403}
  defp classify(404), do: {:not_found_error, 404}
  defp classify(429), do: {:rate_limit_error, 429}
  defp classify(503), do: {:overloaded_error, 529}
  defp classify(504), do: {:timeout_error, 504}
  defp classify(status) when status in 400..499, do: {:invalid_request_error, 400}
  defp classify(_status), do: {:api_error, 500}

  defp context_overflow?(message) do
    lowered = String.downcase(message)
    Enum.any?(@context_overflow_markers, &String.contains?(lowered, &1))
  end

  defp envelope(kind, message) do
    %{"type" => "error", "error" => %{"type" => Atom.to_string(kind), "message" => message}}
  end

  defp extract_message(%{} = body) do
    case body["error"] || body[:error] do
      %{} = error -> message_field(error)
      message when is_binary(message) -> non_empty(message)
      _other -> message_field(body)
    end
  end

  defp extract_message(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> extract_message(decoded)
      _other -> non_empty(body)
    end
  end

  defp extract_message(_body), do: nil

  defp message_field(%{} = map), do: non_empty(map["message"] || map[:message])

  defp non_empty(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp non_empty(_value), do: nil
end
