defmodule Ixway.Egress.ReqLLM.Response do
  @moduledoc """
  Renders translated responses in the client's dialect and supplies the
  provider meters used for settlement. Streaming and buffered responses
  share the same usage and model identity rules.
  """

  alias Ixway.Dialect

  alias Ixway.Egress.{
    AnthropicSSEEncoder,
    BillingUsage,
    GeminiSSEEncoder,
    OpenAIChunkEncoder,
    Request,
    TranslatedReasoning
  }

  alias Ixway.Egress.ReqLLM.Projection

  @typedoc "The input and cache accounting convention of the upstream response."
  @type semantics :: :wire_shape | :bedrock_converse | :openai

  # Both non-streaming bodies are built from the same normalized usage, so the
  # ledger sees identical numbers whichever wire the client speaks — the parity
  # the two egress paths are held to.
  @doc "Renders a buffered success with its translated content, tool calls and normalized usage."
  @spec response_body(
          request :: Request.t(),
          response :: ReqLLM.Response.t(),
          usage :: map() | nil
        ) :: map()
  def response_body(%Request{ingress_dialect: :openai_chat} = request, response, usage),
    do: completion_json(request, response, usage)

  def response_body(%Request{ingress_dialect: :responses} = request, response, usage),
    do: responses_json(request, response, usage)

  def response_body(%Request{ingress_dialect: :gemini} = request, response, usage),
    do: gemini_json(request, response, usage)

  def response_body(%Request{} = request, response, usage),
    do: message_json(request, response, usage)

  # The OpenAI id prefix is not cosmetic: clients and logs key off `chatcmpl-`
  # the way Anthropic clients key off `msg_`.
  @doc "Generates a response ID in the namespace expected by the client dialect."
  @spec message_id(dialect :: atom()) :: String.t()
  def message_id(:openai_chat), do: "chatcmpl-ixway-" <> Ecto.UUID.generate()
  def message_id(:responses), do: "resp_ixway_" <> Ecto.UUID.generate()
  def message_id(:gemini), do: "ixway-" <> Ecto.UUID.generate()
  def message_id(_dialect), do: "msg_ixway_" <> Ecto.UUID.generate()

  # Usage for the closing stream frame, in the client's own vocabulary.
  @doc "Projects the closing stream counters into the client dialect."
  @spec stream_usage(state :: map()) :: map() | nil
  def stream_usage(%{
        ingress_dialect: :openai_chat,
        usage: usage,
        usage_semantics: semantics
      }),
      do: usage |> normalize_usage(semantics) |> openai_usage()

  def stream_usage(%{ingress_dialect: :responses, usage: usage, usage_semantics: semantics}),
    do: usage |> normalize_usage(semantics) |> responses_usage()

  def stream_usage(%{usage: usage, usage_semantics: semantics}),
    do: normalize_usage(usage, semantics)

  # Responses renames Chat Completions' counts and nests the cache detail one
  # level deeper, but the discriminator is the same: `input_tokens` *includes*
  # the cached read, which is the opposite of the Anthropic shape this is
  # built from. Derived from the normalized usage rather than ReqLLM's
  # raw map so the nil-when-unknown rule stays decided in one place.
  defp responses_usage(nil), do: nil

  defp responses_usage(%{} = usage) do
    cached = usage["cache_read_input_tokens"] || 0
    written = usage["cache_creation_input_tokens"] || 0
    input = known_sum([usage["input_tokens"], cached, written])
    output = usage["output_tokens"]

    %{
      "input_tokens" => input,
      "input_tokens_details" => %{"cached_tokens" => cached},
      "output_tokens" => output,
      "total_tokens" => known_sum([input, output])
    }
  end

  # Derived from the normalized Anthropic-shaped usage rather than from
  # ReqLLM's raw map, so that the nil-when-unknown rule is decided in
  # exactly one place. OpenAI's prompt_tokens *includes* cached input, which is
  # the opposite of the Anthropic shape it is built from.
  defp openai_usage(nil), do: nil

  defp openai_usage(%{} = usage) do
    cached = usage["cache_read_input_tokens"] || 0
    written = usage["cache_creation_input_tokens"] || 0
    prompt = known_sum([usage["input_tokens"], cached, written])
    completion = usage["output_tokens"]

    %{
      "prompt_tokens" => prompt,
      "completion_tokens" => completion,
      "total_tokens" => known_sum([prompt, completion]),
      "prompt_tokens_details" => %{"cached_tokens" => cached}
    }
  end

  defp known_sum(counts) do
    if Enum.all?(counts, &(is_integer(&1) and &1 >= 0)), do: Enum.sum(counts)
  end

  # A buffered `GenerateContentResponse` (ADR-0294): reasoning as a
  # `thought: true` part when the client asked for thoughts, text, then each
  # call as one `functionCall` part with parsed arguments.
  defp gemini_json(%Request{} = request, response, usage) do
    thoughts =
      case visible_reasoning(request, response) do
        nil -> []
        thinking -> [%{"text" => thinking, "thought" => true}]
      end

    text =
      case ReqLLM.Response.text(response) do
        text when text in [nil, ""] -> []
        text -> [%{"text" => text}]
      end

    calls =
      for %ReqLLM.ToolCall{} = call <- ReqLLM.Response.tool_calls(response) do
        %{"id" => id, "name" => name, "input" => input} = tool_use_block(call)
        GeminiSSEEncoder.function_call(%{id: id, name: name, args: input})
      end

    GeminiSSEEncoder.response(
      %{id: message_id(:gemini), model: echo_model(request)},
      thoughts ++ text ++ calls,
      %{
        "finishReason" => GeminiSSEEncoder.finish_reason(ReqLLM.Response.finish_reason(response)),
        usage: GeminiSSEEncoder.usage_metadata(usage)
      }
    )
  end

  defp completion_json(%Request{} = request, response, usage) do
    text = ReqLLM.Response.text(response) || ""
    tool_calls = ReqLLM.Response.tool_calls(response)

    message =
      %{"role" => "assistant", "content" => if(text == "", do: nil, else: text)}
      |> then(fn message ->
        case visible_reasoning(request, response) do
          nil -> message
          reasoning -> Map.put(message, "reasoning_content", reasoning)
        end
      end)
      |> then(fn message ->
        if tool_calls == [],
          do: message,
          else: Map.put(message, "tool_calls", Enum.map(tool_calls, &openai_tool_call/1))
      end)

    body = %{
      "id" => message_id(:openai_chat),
      "object" => "chat.completion",
      "created" => System.system_time(:second),
      # Echo the *requested* model id; the served model is recorded in the trace.
      "model" => echo_model(request),
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" =>
            OpenAIChunkEncoder.finish_reason(ReqLLM.Response.finish_reason(response))
        }
      ]
    }

    # Omitted rather than zeroed when unknown: a fabricated zero would settle
    # as a trusted $0.
    case openai_usage(usage) do
      nil -> body
      openai -> Map.put(body, "usage", openai)
    end
  end

  # The non-streamed Responses body. Codex always streams, so this path
  # serves plain SDK callers — but it has to agree with the encoder above,
  # because settlement reads usage from whichever one ran and the ledger must
  # not depend on the client's `stream` flag.
  defp responses_json(%Request{} = request, response, usage) do
    text = ReqLLM.Response.text(response) || ""
    tool_calls = ReqLLM.Response.tool_calls(response)

    message =
      if text == "" do
        []
      else
        [
          %{
            "id" => "msg_ixway_0",
            "type" => "message",
            "status" => "completed",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
          }
        ]
      end

    calls =
      tool_calls
      |> Enum.with_index()
      |> Enum.map(fn {call, index} -> responses_function_call(call, index) end)

    reasoning =
      case visible_reasoning(request, response) do
        nil ->
          []

        text ->
          [
            %{
              "id" => "rs_ixway_0",
              "type" => "reasoning",
              "summary" => [%{"type" => "summary_text", "text" => text}],
              "encrypted_content" => TranslatedReasoning.marker()
            }
          ]
      end

    # `:length` is the only truncation `ReqLLM.Response.finish_reason/1` can
    # return — its vocabulary is a closed atom set, so the `:max_tokens` and
    # string spellings the *encoder* accepts (its input is the normalized
    # stream's reason, which is looser) can never match here. Dialyzer caught
    # that: the wider test compiled fine and silently reported a truncated
    # non-streamed turn as `completed`.
    status =
      if ReqLLM.Response.finish_reason(response) == :length,
        do: "incomplete",
        else: "completed"

    body = %{
      "id" => message_id(:responses),
      "object" => "response",
      "created_at" => System.system_time(:second),
      "status" => status,
      # Nothing stored this response: the id is Ixway's, not a provider's.
      "store" => false,
      # Echo the *requested* model id; the served model is recorded in the trace.
      "model" => echo_model(request),
      "output" => reasoning ++ message ++ calls
    }

    # Omitted rather than zeroed when unknown.
    case responses_usage(usage) do
      nil -> body
      responses -> Map.put(body, "usage", responses)
    end
  end

  defp responses_function_call(%ReqLLM.ToolCall{id: id, function: function}, index) do
    name = function[:name] || function["name"] || ""
    raw = function[:arguments] || function["arguments"]

    %{
      "id" => "fc_ixway_#{index}",
      "type" => "function_call",
      "status" => "completed",
      "name" => name,
      "call_id" => id,
      "arguments" => encode_arguments(raw)
    }
  end

  defp openai_tool_call(%ReqLLM.ToolCall{id: id, function: function}) do
    name = function[:name] || function["name"] || ""
    raw = function[:arguments] || function["arguments"]

    %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => encode_arguments(raw)}
    }
  end

  # Both OpenAI-family wires carry tool arguments as a JSON *string*, never as
  # an object, and ReqLLM hands back either depending on the provider.
  defp encode_arguments(%{} = map), do: Jason.encode!(map)
  defp encode_arguments(binary) when is_binary(binary), do: binary
  defp encode_arguments(_other), do: "{}"

  defp message_json(%Request{} = request, response, usage) do
    text = ReqLLM.Response.text(response) || ""
    tool_calls = ReqLLM.Response.tool_calls(response)

    text_blocks =
      if text != "" or tool_calls == [] do
        [%{"type" => "text", "text" => text}]
      else
        []
      end

    thinking_blocks =
      case visible_reasoning(request, response) do
        nil ->
          []

        thinking ->
          [
            %{
              "type" => "thinking",
              "thinking" => thinking,
              "signature" => TranslatedReasoning.marker()
            }
          ]
      end

    %{
      "id" => message_id(request.ingress_dialect),
      "type" => "message",
      "role" => "assistant",
      # Echo the *requested* model id: the client pattern-matches
      # the id it asked for; the served model is recorded in the trace.
      "model" => echo_model(request),
      "content" => thinking_blocks ++ text_blocks ++ Enum.map(tool_calls, &tool_use_block/1),
      "stop_reason" => AnthropicSSEEncoder.stop_reason(ReqLLM.Response.finish_reason(response)),
      "stop_sequence" => nil,
      # Unknown usage stays null — the keys clients dereference are
      # present, but no zero is fabricated for the extractor to price.
      "usage" => usage || %{"input_tokens" => nil, "output_tokens" => nil}
    }
  end

  # The upstream's reasoning when the client asked to see it (ADR-0197), and
  # otherwise a translation loss if there was any to lose.
  defp visible_reasoning(%Request{} = request, response) do
    case ReqLLM.Response.thinking(response) do
      text when text in [nil, ""] ->
        nil

      text ->
        if TranslatedReasoning.visible?(request.ingress_dialect, request.parsed_body) do
          text
        else
          Projection.emit_loss(:reasoning)
          nil
        end
    end
  end

  @doc "Returns the requested model name when available, falling back to the routed target."
  @spec echo_model(request :: Request.t()) :: String.t() | nil
  def echo_model(%Request{parsed_body: %{"model" => requested}}) when is_binary(requested),
    do: requested

  def echo_model(%Request{target_model: target_model}), do: target_model

  defp tool_use_block(%ReqLLM.ToolCall{id: id, function: function}) do
    name = function[:name] || function["name"] || ""
    raw_arguments = function[:arguments] || function["arguments"]

    input =
      case raw_arguments do
        %{} = arguments ->
          arguments

        arguments when is_binary(arguments) ->
          case Jason.decode(arguments) do
            {:ok, %{} = decoded} -> decoded
            _other -> %{}
          end

        _other ->
          %{}
      end

    %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}
  end

  # OpenAI-family usage includes cached tokens in the input count;
  # Anthropic's native shape excludes them. The discriminator is the presence
  # of the explicit cache keys, not a provider-name allowlist — Anthropic's
  # wire is also served through Bedrock, Vertex and Azure. Provider detail
  # shapes are consulted first, because ReqLLM computes `cached_tokens: 0` for
  # shapes it does not recognize.
  @doc "Converts upstream counters to exclusive input counts for the translated response."
  @spec normalize_usage(usage :: map() | nil, semantics :: semantics()) ::
          map() | nil
  def normalize_usage(%{usage_reported: reported} = usage, _semantics) when is_map(reported),
    do: BillingUsage.wire(usage)

  def normalize_usage(usage, :bedrock_converse) when is_map(usage) do
    case BillingUsage.prepare(usage, :bedrock_converse) do
      nil -> nil
      prepared -> BillingUsage.wire(prepared)
    end
  end

  def normalize_usage(usage, _semantics) when is_map(usage) do
    usage
    |> usage_counts()
    |> normalize_usage_counts()
  end

  def normalize_usage(_usage, _semantics), do: nil

  defp usage_counts(usage) do
    %{
      input: first_number(usage, [:input_tokens, :prompt_tokens]) || 0,
      output: first_number(usage, [:output_tokens, :completion_tokens]) || 0,
      cache_read: cache_read_tokens(usage) || 0,
      cache_write: cache_write_tokens(usage) || 0,
      explicit_cache_shape?: input_excludes_cached?(usage)
    }
  end

  # ReqLLM fabricates an all-zero usage map when the upstream reported none;
  # indistinguishable from a real all-zero, which a successful completion
  # cannot produce. Absent beats wrong: unknown.
  defp normalize_usage_counts(%{input: 0, output: 0, cache_read: 0, cache_write: 0}), do: nil

  defp normalize_usage_counts(counts) do
    %{
      "input_tokens" => normalized_input(counts),
      "cache_read_input_tokens" => counts.cache_read,
      "cache_creation_input_tokens" => counts.cache_write,
      "output_tokens" => counts.output
    }
  end

  defp normalized_input(%{input: input, explicit_cache_shape?: true}), do: input

  defp normalized_input(%{input: input, cache_read: cache_read, cache_write: cache_write}) do
    max(input - cache_read - cache_write, 0)
  end

  defp input_excludes_cached?(usage) do
    Enum.any?(
      [
        :cache_read_input_tokens,
        "cache_read_input_tokens",
        :cache_creation_input_tokens,
        "cache_creation_input_tokens"
      ],
      &Map.has_key?(usage, &1)
    )
  end

  defp cache_read_tokens(usage) do
    usage_detail(usage, :prompt_tokens_details, :cached_tokens) ||
      first_number(usage, [:cache_read_input_tokens, :prompt_cache_hit_tokens, :cached_tokens])
  end

  defp cache_write_tokens(usage) do
    usage_detail(usage, :prompt_tokens_details, :cache_write_tokens) ||
      usage_detail(usage, :input_tokens_details, :cache_write_tokens) ||
      first_number(usage, [:cache_creation_input_tokens, :cache_creation_tokens])
  end

  defp first_number(usage, keys), do: Enum.find_value(keys, &usage_number(usage, &1))

  # The normalized shape settlement speaks (`Ixway.Pricing` moduledoc);
  # riding on `Result.usage` so spend is never re-derived from bytes this
  # module synthesized. `nil` — usage unknown — stays `nil`.
  @doc "Converts normalized counters for the ledger while retaining unknown usage."
  @spec settlement_usage(usage :: map() | nil, semantics :: semantics()) :: map() | nil
  def settlement_usage(nil, _semantics), do: nil

  def settlement_usage(usage, :openai) do
    usage
    |> Dialect.Anthropic.normalize_usage()
    |> Map.put("cache_write_tokens", usage["cache_creation_input_tokens"])
    |> Map.put("cache_write_5m_tokens", nil)
  end

  def settlement_usage(usage, _semantics), do: Dialect.Anthropic.normalize_usage(usage)

  defp usage_number(usage, key) do
    case usage[key] || usage[Atom.to_string(key)] do
      value when is_number(value) -> value
      _other -> nil
    end
  end

  defp usage_detail(usage, outer_key, inner_key) do
    case usage[outer_key] || usage[Atom.to_string(outer_key)] do
      %{} = details -> usage_number(details, inner_key)
      _other -> nil
    end
  end
end
